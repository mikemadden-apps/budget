import CoreData
import Foundation

/// Imports Monarch's transaction export (monarch.com → Settings → Data →
/// Export transactions, a CSV with Date, Merchant, Category, Account,
/// Original Statement, Notes, Amount, Tags). Your Monarch categories become
/// locked history, which also teaches the auto-categorizer your habits.
enum MonarchImporter {
    struct Result {
        var imported = 0
        var skipped = 0
        var accounts = 0
        var categoriesCreated = 0
    }

    enum ImportError: LocalizedError {
        case notMonarch(String), noHousehold
        var errorDescription: String? {
            switch self {
            case .notMonarch(let header): return "This doesn't look like a Monarch transactions export. Its first line is: \(header.prefix(120))"
            case .noHousehold: return "Create your household first."
            }
        }
    }

    /// RFC 4180-ish CSV parser (quotes, doubled quotes, newlines in quotes).
    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var it = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        while true {
            let c: Unicode.Scalar
            if let p = pending { c = p; pending = nil } else if let n = it.next() { c = n } else { break }
            if inQuotes {
                if c == "\"" {
                    if let n = it.next() {
                        if n == "\"" { field.unicodeScalars.append("\"") } else { inQuotes = false; pending = n }
                    } else { inQuotes = false }
                } else {
                    field.unicodeScalars.append(c)
                }
            } else {
                switch c {
                case "\"": inQuotes = true
                case ",": row.append(field); field = ""
                case "\r": break
                case "\n": row.append(field); rows.append(row); row = []; field = ""
                default: field.unicodeScalars.append(c)
                }
            }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    static func lastFour(_ name: String) -> String? {
        if let r = name.range(of: "\\(\\.\\.\\.(\\d{4})\\)", options: .regularExpression) {
            return String(name[r].filter(\.isNumber))
        }
        if let r = name.range(of: "\\d{4}(?=\\D*$)", options: .regularExpression) { return String(name[r]) }
        return nil
    }

    private static func fnv(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    private static func amount(_ s: String) -> Double? {
        var t = s.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespaces)
        var negative = false
        if t.hasPrefix("(") && t.hasSuffix(")") { negative = true; t = String(t.dropFirst().dropLast()) }
        guard let v = Double(t) else { return nil }
        return negative ? -v : v
    }

    static func importCSV(_ data: Data) async throws -> Result {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ImportError.notMonarch("(unreadable file)")
        }
        let rows = parseCSV(text)
        guard let header = rows.first?.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }),
              let iDate = header.firstIndex(of: "date"), let iAmount = header.firstIndex(of: "amount") else {
            throw ImportError.notMonarch(rows.first?.joined(separator: ",") ?? "(empty)")
        }
        func idx(_ name: String) -> Int? { header.firstIndex(of: name) }
        let iMerchant = idx("merchant"), iCategory = idx("category"), iAccount = idx("account")
        let iOriginal = idx("original statement"), iNotes = idx("notes"), iTags = idx("tags")

        let ctx = Persistence.shared.newBackgroundContext()
        return try await ctx.perform {
            guard let h = Persistence.shared.currentHousehold(in: ctx) else { throw ImportError.noHousehold }
            var result = Result()
            var categorizer = Categorizer(household: h, ctx: ctx)
            let categoriesBefore = (h.categories ?? []).count

            let existingReq = NSFetchRequest<NSDictionary>(entityName: "Txn")
            existingReq.resultType = .dictionaryResultType
            existingReq.propertiesToFetch = ["externalID"]
            existingReq.predicate = NSPredicate(format: "household == %@ AND source == %@", h, "monarch")
            var seen = Set(((try? ctx.fetch(existingReq)) ?? []).compactMap { $0["externalID"] as? String })

            var accountsByName: [String: Account] = [:]
            var created: [Account] = []
            let allAccounts = Array(h.accounts ?? [])
            func account(for name: String) -> Account {
                if let a = accountsByName[name] { return a }
                let mask = lastFour(name)
                if let mask, let real = allAccounts.first(where: { $0.mask == mask && $0.source != "monarch" && $0.source != "manual" }) {
                    accountsByName[name] = real
                    return real
                }
                if let archived = allAccounts.first(where: { $0.source == "monarch" && $0.name == name }) {
                    accountsByName[name] = archived
                    return archived
                }
                let a = Account(context: ctx)
                Persistence.shared.assign(a, to: h, in: ctx)
                a.id = UUID()
                a.name = name
                a.mask = mask
                a.source = "monarch"
                a.kind = AccountKind.other.rawValue
                a.institution = "Monarch history"
                a.includeInBudget = true
                a.includeInNetWorth = false
                a.household = h
                accountsByName[name] = a
                created.append(a)
                result.accounts += 1
                return a
            }

            var occurrences: [String: Int] = [:]
            for (n, row) in rows.dropFirst().enumerated() {
                func col(_ i: Int?) -> String {
                    guard let i, i < row.count else { return "" }
                    return row[i].trimmingCharacters(in: .whitespaces)
                }
                guard let date = DayParser.parse(col(iDate)), let amt = amount(col(iAmount)) else {
                    if row.count > 1 { result.skipped += 1 }
                    continue
                }
                let merchant = col(iMerchant), accountName = col(iAccount), original = col(iOriginal)
                let base = [col(iDate), String(format: "%.2f", amt), merchant, accountName, original].joined(separator: "|")
                let k = occurrences[base, default: 0]
                occurrences[base] = k + 1
                let ext = "mm:" + fnv(base + "|\(k)")
                if seen.contains(ext) { result.skipped += 1; continue }
                seen.insert(ext)

                let t = Txn(context: ctx)
                Persistence.shared.assign(t, to: h, in: ctx)
                t.id = UUID()
                t.externalID = ext
                t.source = "monarch"
                t.household = h
                t.date = date
                t.amount = amt
                t.merchant = merchant.isEmpty ? original : merchant
                t.merchantKey = Categorizer.merchantKey(t.merchant)
                t.originalDescription = original.isEmpty ? nil : original
                t.accountName = accountName
                var notes = col(iNotes)
                let tags = col(iTags)
                if !tags.isEmpty { notes += (notes.isEmpty ? "" : "\n") + "Tags: " + tags }
                t.notes = notes.isEmpty ? nil : notes
                if !accountName.isEmpty { t.account = account(for: accountName) }
                let cat = col(iCategory)
                if !cat.isEmpty {
                    t.category = categorizer.ensureCategory(named: cat, ctx: ctx)
                    t.categoryLocked = true
                    if t.category?.isTransfer == true { t.hidden = false }
                }
                result.imported += 1
                if n % 1000 == 999 { try ctx.save() }
            }
            result.categoriesCreated = max(0, (h.categories ?? []).count - categoriesBefore)
            InvestmentAccounts.takeOffBudget(created)
            reconcile(household: h, ctx: ctx)
            ReplacedCards.removeCopies(household: h, ctx: ctx)
            if ctx.hasChanges { try ctx.save() }
            return result
        }
    }

    /// Keeps Monarch history and live bank data from double-counting:
    /// moves history onto a linked account with the same last 4 digits, and
    /// drops history from the date live data for that account begins.
    static func reconcile(household h: Household, ctx: NSManagedObjectContext) {
        let accounts = Array(h.accounts ?? [])
        let live = accounts.filter { $0.source == "plaid" || $0.source == "simplefin" }

        for archived in accounts where archived.source == "monarch" {
            guard let mask = archived.mask,
                  let real = live.first(where: { $0.mask == mask }) else { continue }
            for t in archived.transactions ?? [] { t.account = real }
            ctx.delete(archived)
        }

        for a in live {
            let req = NSFetchRequest<Txn>(entityName: "Txn")
            req.predicate = NSPredicate(format: "account == %@ AND source != %@", a, "monarch")
            req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            req.fetchLimit = 1
            guard let earliest = (try? ctx.fetch(req))?.first?.date else { continue }
            let old = NSFetchRequest<Txn>(entityName: "Txn")
            old.predicate = NSPredicate(format: "account == %@ AND source == %@ AND date >= %@",
                                        a, "monarch", earliest as NSDate)
            for t in (try? ctx.fetch(old)) ?? [] { ctx.delete(t) }
        }
    }
}
