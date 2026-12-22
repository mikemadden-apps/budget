import CoreData
import SwiftUI
import UIKit

/// Categorizes transactions: Apple's on-device model first (free, nothing
/// leaves the phone), then Claude (Anthropic API, your own key) only for the
/// merchants the phone isn't sure about.
///
/// What goes to Claude: a merchant name and up to three bank descriptions,
/// scrubbed of numbers, emails and links, with the category it's filed under
/// now, plus examples of how you file other merchants. No amounts, dates, account details
/// or notes. Income, checks and anything through PayPal, Venmo or Zelle
/// are never sent.
///
/// - New transactions: after each sync, merchants the app has no rule or
///   history for are sent in batches, and the answers are remembered on this
///   device so each merchant is only asked about once.
/// - Past transactions: the Review screen asks about merchants you haven't
///   categorized yourself (including Monarch's imported categories) and lists
///   suggested changes for you to approve.
enum AICategorizer {
    static let keyName = "anthropic.key"
    static let model = "claude-haiku-5-5"
    static var apiKey: String? { Keychain.get(keyName).flatMap { $0.isEmpty ? nil : $0 } }

    // MARK: Request / response

    struct Item: Encodable {
        let i: Int
        let merchant: String
        let descriptions: [String]
        let current: String?
    }

    /// What Claude gets to see of a description: letters only, no card,
    /// reference, store or phone numbers, emails or links.
    static func scrub(_ s: String) -> String {
        var t = s
        for pattern in [#"\S+@\S+"#, #"https?://\S+"#, #"www\.\S+"#, #"[A-Za-z]*\d[\w\-/#*.]*"#] {
            t = t.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        t = t.replacingOccurrences(of: #"[#*:]+"#, with: " ", options: .regularExpression)
        return t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Income and payments to people stay on the device.
    static func shareable(_ g: Group) -> Bool {
        if g.id.hasSuffix("|+") { return false }
        return !AIPolicy.mayBePersonal([g.merchant] + g.descriptions, bankCategory: g.bankCategory)
    }

    struct Answer: Codable {
        let i: Int
        let category: String
        let confidence: String
    }

    struct CategoryInfo {
        let name: String
        let group: String
    }

    enum AIError: LocalizedError {
        case noKey, http(Int, String), noAnswer
        var errorDescription: String? {
            switch self {
            case .noKey: return "Add your Anthropic API key in Settings first."
            case .http(401, _): return "Anthropic didn't accept the API key."
            case .http(429, _): return "Anthropic rate limit hit. Wait a minute and try again."
            case .http(let code, let body): return "Anthropic error \(code): \(body.prefix(200))"
            case .noAnswer: return "Claude didn't return categories for that batch."
            }
        }
    }

    private struct Response: Decodable {
        struct Block: Decodable {
            let type: String
            let input: Input?
        }
        struct Input: Decodable { let results: [Answer] }
        let content: [Block]
    }

    static func classify(_ items: [Item], categories: [CategoryInfo],
                         examples: [Categorizer.Example]) async throws -> [Answer] {
        guard let key = apiKey else { throw AIError.noKey }
        let names = categories.map(\.name)
        let list = Dictionary(grouping: categories, by: \.group)
            .sorted { (Categorizer.groupOrder.firstIndex(of: $0.key) ?? 99) < (Categorizer.groupOrder.firstIndex(of: $1.key) ?? 99) }
            .map { "\($0.key): " + $0.value.map(\.name).joined(separator: ", ") }
            .joined(separator: "\n")

        let habits = examples.prefix(60).map { "\(scrub($0.merchant)): \($0.category)" }.joined(separator: "\n")
        let system = """
        You categorize a family's bank and credit card transactions for their budget. They live in \
        Washington, DC. For each merchant, choose exactly one category from this list (use the name exactly):

        \(list)

        Guidance:
        - Descriptions have numbers removed for privacy.
        - Payments to a credit card, and money moved between the family's own accounts \
        (including brokerage, 529 and savings transfers), are transfers, not spending: use \
        "Credit Card Payment" or "Transfer".
        - A bill paid automatically is filed by what it's for. "Autopay" says nothing about the category: \
        "Auto Payment" is only for a car loan or lease, and "Loan Repayment" is never a credit card.
        - Prefer the most specific category that fits (Clothing over Shopping).
        - "current" is where the merchant is filed now. Keep it unless it's clearly wrong.
        - Refunds take the category of what was bought.
        - Use the descriptions to tell apart merchants that look alike (e.g. Amazon groceries vs. shopping).
        - confidence: "high" if clear from the name, "medium" if a reasonable guess, "low" if unclear.
        \(habits.isEmpty ? "" : "How this family files other merchants (follow these habits):\n" + habits)

        Record every item with the record_categories tool.
        """

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let itemsJSON = String(data: try encoder.encode(items), encoding: .utf8) ?? "[]"

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 8000,
            "system": system,
            "tools": [[
                "name": "record_categories",
                "description": "Record the category chosen for each merchant.",
                "input_schema": [
                    "type": "object",
                    "properties": [
                        "results": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "i": ["type": "integer"],
                                    "category": ["type": "string", "enum": names],
                                    "confidence": ["type": "string", "enum": ["high", "medium", "low"]],
                                ],
                                "required": ["i", "category", "confidence"],
                            ],
                        ],
                    ],
                    "required": ["results"],
                ],
            ]],
            "tool_choice": ["type": "tool", "name": "record_categories"],
            "messages": [["role": "user", "content": "Categorize these merchants:\n\(itemsJSON)"]],
        ]

        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 120

        var attempt = 0
        while true {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                let r = try JSONDecoder().decode(Response.self, from: data)
                guard let results = r.content.first(where: { $0.type == "tool_use" })?.input?.results else {
                    throw AIError.noAnswer
                }
                return results
            }
            // Retry briefly on rate limits and overload.
            if (status == 429 || status == 529 || status >= 500), attempt < 3 {
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(attempt) * 8_000_000_000)
                continue
            }
            throw AIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    // MARK: Merchant groups

    /// All the transactions for one merchant (and direction: in vs. out).
    struct Group: Identifiable {
        let id: String              // merchantKey + "|" + sign
        let merchant: String
        let descriptions: [String]
        let typicalAmount: Double
        let txnIDs: [NSManagedObjectID]
        let current: String?        // most common current category
        let account: String
        let bankCategory: String?
        /// Filed by Monarch's import, as opposed to the bank, the AI or nothing.
        let fromMonarch: Bool
    }

    static func groupKey(_ t: Txn) -> String? {
        guard let k = t.merchantKey, !k.isEmpty else { return nil }
        return k + "|" + (t.amount > 0 ? "+" : "-")
    }

    /// Builds merchant groups from the transactions matching `predicate`.
    static func groups(predicate: NSPredicate, ctx: NSManagedObjectContext) -> [Group] {
        let req = NSFetchRequest<Txn>(entityName: "Txn")
        req.predicate = predicate
        req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        req.relationshipKeyPathsForPrefetching = ["category", "account"]
        let txns = (try? ctx.fetch(req)) ?? []
        var byKey: [String: [Txn]] = [:]
        var order: [String] = []
        for t in txns {
            guard let k = groupKey(t) else { continue }
            if byKey[k] == nil { order.append(k) }
            byKey[k, default: []].append(t)
        }
        return order.compactMap { k in
            guard let list = byKey[k], let latest = list.first else { return nil }
            var descs: [String] = []
            for t in list {
                if let d = t.originalDescription, !d.isEmpty, !descs.contains(d) { descs.append(d) }
                if descs.count == 3 { break }
            }
            let amounts = list.map(\.amount).sorted()
            let counts = Dictionary(grouping: list.compactMap { $0.category?.name }, by: { $0 }).mapValues(\.count)
            let kind = latest.account?.accountKind.label ?? "Account"
            return Group(id: k, merchant: latest.displayMerchant, descriptions: descs,
                         typicalAmount: amounts[amounts.count / 2], txnIDs: list.map(\.objectID),
                         current: counts.max { $0.value < $1.value }?.key,
                         account: kind, bankCategory: latest.plaidCategory,
                         fromMonarch: list.contains(where: \.categoryLocked))
        }
    }

    static func categoryInfo(_ h: Household) -> [CategoryInfo] {
        // Two categories can share a name (nothing prevents it), but the
        // models need a list of distinct choices.
        var seen = Set<String>()
        return (h.categories ?? []).sorted { $0.sortOrder < $1.sortOrder }
            .compactMap { c in c.name.map { CategoryInfo(name: $0, group: c.group ?? "Other") } }
            .filter { seen.insert($0.name).inserted }
    }

    /// Sends groups to Claude in batches, a few at a time. Calls `progress`
    /// with the number of groups done.
    static func classifyWithClaude(_ groups: [Group], categories: [CategoryInfo], examples: [Categorizer.Example],
                                   progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Answer] {
        let batchSize = 50
        let batches = stride(from: 0, to: groups.count, by: batchSize).map {
            Array(groups[$0..<min($0 + batchSize, groups.count)])
        }
        var out: [String: Answer] = [:]
        var done = 0
        // Three batches at a time.
        for chunkStart in stride(from: 0, to: batches.count, by: 3) {
            let chunk = Array(batches[chunkStart..<min(chunkStart + 3, batches.count)])
            let results = try await withThrowingTaskGroup(of: [(String, Answer)].self) { tg in
                for batch in chunk {
                    tg.addTask {
                        let items = batch.enumerated().map { i, g in
                            Item(i: i, merchant: scrub(g.merchant),
                                 descriptions: g.descriptions.map(scrub).filter { !$0.isEmpty },
                                 current: g.current)
                        }
                        let answers = try await classify(items, categories: categories, examples: examples)
                        return answers.compactMap { a in
                            a.i >= 0 && a.i < batch.count ? (batch[a.i].id, a) : nil
                        }
                    }
                }
                var all: [(String, Answer)] = []
                for try await r in tg { all += r }
                return all
            }
            for (k, a) in results { out[k] = a }
            done += chunk.reduce(0) { $0 + $1.count }
            await progress(min(done, groups.count))
        }
        return out
    }

    // MARK: Hybrid: phone first, then Claude for the rest

    struct Suggestion: Codable {
        let answer: Answer
        /// "iPhone", "Claude", or "asked": Claude wasn't sure either.
        let source: String

        var usable: Bool {
            AIPolicy.usable(category: answer.category, confidence: answer.confidence, fromClaude: source == "Claude")
        }
    }

    /// Whether to ask Claude: the phone has no sure answer, or it disagrees
    /// with the category the merchant has now.
    private static func needsClaude(_ g: Group, _ f: Suggestion?) -> Bool {
        guard shareable(g) else { return false }
        guard let f else { return true }
        return f.source == "iPhone" && (!f.usable || f.answer.category != g.current)
    }

    static var canRun: Bool { OnDeviceCategorizer.isAvailable || apiKey != nil }

    /// Runs the on-device model over every group, then sends the groups it
    /// wasn't confident about (and that are OK to share) to Claude, if you've
    /// added a key. `progress(phase, done, total)` reports along the way.
    /// A placeholder answer meaning "asked, no usable answer".
    static let noAnswer = Answer(i: 0, category: "", confidence: "low")

    /// Groups still waiting for an answer, given what's been saved so far.
    static func pending(_ groups: [Group], _ found: [String: Suggestion]) -> (onDevice: Int, claude: Int) {
        let onDevice = OnDeviceCategorizer.isAvailable ? groups.filter { found[$0.id] == nil }.count : 0
        guard apiKey != nil else { return (onDevice, 0) }
        let claude = groups.filter { needsClaude($0, found[$0.id]) }.count
        return (onDevice, claude)
    }

    /// Runs the on-device model over every group not answered yet, then sends
    /// the groups it wasn't sure about or would change (and that are OK to
    /// share) to Claude, if you've added a key. Starts from `existing` and calls `save`
    /// as it goes, so an interrupted scan can resume where it stopped.
    static func suggest(_ groups: [Group], categories: [CategoryInfo], examples: [Categorizer.Example],
                        existing: [String: Suggestion] = [:],
                        save: @escaping @MainActor ([String: Suggestion]) -> Void = { _ in },
                        progress: @escaping @MainActor (String, Int, Int) -> Void) async throws -> [String: Suggestion] {
        var out = existing
        if OnDeviceCategorizer.isAvailable {
            let todo = groups.filter { out[$0.id] == nil }
            let doneBefore = groups.count - todo.count
            for (n, g) in todo.enumerated() {
                if Task.isCancelled { break }
                let a = await OnDeviceCategorizer.classify(g, categories: categories, examples: examples)
                out[g.id] = Suggestion(answer: a ?? noAnswer, source: "iPhone")
                if n % 10 == 9 || n == todo.count - 1 { await save(out) }
                if n % 5 == 0 || n == todo.count - 1 {
                    await progress("On this iPhone", doneBefore + n + 1, groups.count)
                }
            }
            if Task.isCancelled { await save(out); return out }
        }
        guard apiKey != nil else { return out }
        let leftovers = groups.filter { needsClaude($0, out[$0.id]) }
        for start in stride(from: 0, to: leftovers.count, by: 150) {
            if Task.isCancelled { break }
            let chunk = Array(leftovers[start..<min(start + 150, leftovers.count)])
            await progress("Asking Claude about the rest", start, leftovers.count)
            let answers = try await classifyWithClaude(chunk, categories: categories, examples: examples) { _ in }
            for g in chunk {
                let a = answers[g.id] ?? noAnswer
                // If Claude isn't sure either, suggest nothing.
                if a.confidence != "low" || out[g.id] == nil || out[g.id]?.answer.category == "" {
                    out[g.id] = Suggestion(answer: a, source: "Claude")
                } else if let prior = out[g.id] {
                    out[g.id] = Suggestion(answer: noAnswer, source: "asked")
                }
            }
            await save(out)
        }
        if !leftovers.isEmpty { await progress("Asking Claude about the rest", leftovers.count, leftovers.count) }
        return out
    }

    // MARK: Saved review scan (this device)

    private static var scanURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ai-review-scan-2.json")
    }

    static func loadScan() -> [String: Suggestion] {
        guard let data = try? Data(contentsOf: scanURL),
              let d = try? JSONDecoder().decode([String: Suggestion].self, from: data) else { return [:] }
        return d
    }

    static func saveScan(_ d: [String: Suggestion]) {
        if let data = try? JSONEncoder().encode(d) { try? data.write(to: scanURL, options: .atomic) }
    }

    static func clearScan() { try? FileManager.default.removeItem(at: scanURL) }

    // MARK: Remembered answers (this device)

    private static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ai-categories-2.json")
    }

    /// merchant group key → category name
    static func cache() -> [String: String] {
        guard let data = try? Data(contentsOf: cacheURL),
              let d = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return d
    }

    static func remember(_ new: [String: String]) {
        var c = cache()
        c.merge(new) { _, n in n }
        if let data = try? JSONEncoder().encode(c) { try? data.write(to: cacheURL, options: .atomic) }
    }

    /// One time: earlier versions remembered the phone's weaker guesses, even
    /// ones you didn't apply. Refiles transactions that got one, then forgets
    /// them. Leaves everything you or Monarch categorized alone.
    static func forgetOldGuesses(household h: Household, ctx: NSManagedObjectContext) {
        let dir = cacheURL.deletingLastPathComponent()
        let old = dir.appendingPathComponent("ai-categories.json")
        if let data = try? Data(contentsOf: old) {
            let guesses = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
            let categorizer = Categorizer(household: h, ctx: ctx)
            let req = NSFetchRequest<Txn>(entityName: "Txn")
            req.predicate = NSPredicate(format: "household == %@ AND categoryLocked == NO", h)
            for t in (try? ctx.fetch(req)) ?? [] {
                guard let k = groupKey(t), let g = guesses[k], t.category?.name == g else { continue }
                t.category = nil
                categorizer.categorize(t)
            }
        }
        for name in ["ai-categories.json", "ai-asked.json", "ai-review-scan.json"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Leaves out answers that would lose detail or count a transfer as spending.
    static func improves(_ category: String, on g: Group, categories: [CategoryInfo]) -> Bool {
        func kind(_ name: String?) -> AIPolicy.Kind? {
            categories.first { $0.name == name }.map { .init(name: $0.name, group: $0.group, isTransfer: $0.group == "Transfers") }
        }
        guard let new = kind(category) else { return false }
        return AIPolicy.worthSuggesting(new, over: kind(g.current))
    }

    static func isMoneyMovement(_ g: Group) -> Bool {
        AIPolicy.isMoneyMovement([g.merchant] + g.descriptions, bankCategory: g.bankCategory)
    }

    // MARK: Merchants without a confident answer (this device)

    private static var askedURL: URL { cacheURL.deletingLastPathComponent().appendingPathComponent("ai-asked-2.json") }

    static func askedBefore() -> [String: AIPolicy.Asked] {
        guard let data = try? Data(contentsOf: askedURL),
              let d = try? JSONDecoder().decode([String: AIPolicy.Asked].self, from: data) else { return [:] }
        return d
    }

    private static func rememberAsked(_ new: [String: AIPolicy.Asked]) {
        guard !new.isEmpty else { return }
        let all = askedBefore().merging(new) { _, n in n }
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: askedURL, options: .atomic) }
    }

    // MARK: After a sync

    /// Asks Claude about merchants in recent, not-hand-categorized
    /// transactions that have no rule, history or remembered answer, then
    /// re-categorizes those transactions.
    static func categorizeNew(household h: Household) async {
        guard canRun else { return }
        let ctx = Persistence.shared.newBackgroundContext()
        let since = Date().addingTimeInterval(-120 * 86_400)
        let pending: (groups: [Group], cats: [CategoryInfo], examples: [Categorizer.Example])? = await ctx.perform {
            guard let hh = try? ctx.existingObject(with: h.objectID) as? Household else { return nil }
            let known = cache()
            let asked = askedBefore()
            let hasKey = apiKey != nil
            let categorizer = Categorizer(household: hh, ctx: ctx)
            let pred = NSPredicate(format: "household == %@ AND categoryLocked == NO AND date >= %@ AND source IN %@",
                                   hh, since as NSDate, ["plaid", "simplefin"])
            let all = groups(predicate: pred, ctx: ctx)
            let unknown = all.filter { g in
                guard known[g.id] == nil, !isMoneyMovement(g),
                      AIPolicy.shouldAsk(asked[g.id], claudeAvailable: hasKey && shareable(g)) else { return false }
                // Skip merchants your rules or past choices already decide.
                guard let first = g.txnIDs.first, let t = try? ctx.existingObject(with: first) as? Txn else { return false }
                return !categorizer.decidesWithoutAI(t)
            }
            return (Array(unknown.prefix(400)), categoryInfo(hh), categorizer.examples)
        }
        guard let pending, !pending.groups.isEmpty else { return }
        guard let answers = try? await suggest(pending.groups, categories: pending.cats, examples: pending.examples, progress: { _, _, _ in }) else { return }
        let byID = Dictionary(uniqueKeysWithValues: pending.groups.map { ($0.id, $0) })
        remember(answers.filter { id, s in
            guard s.usable, let g = byID[id] else { return false }
            return s.answer.category == g.current || improves(s.answer.category, on: g, categories: pending.cats)
        }.mapValues(\.answer.category))
        // Note the unsure ones too, so they aren't asked about after every
        // sync. (An empty on-device answer means the model failed: try again.)
        rememberAsked(answers.filter { !$0.value.usable }
            .filter { $0.value.source != "iPhone" || !$0.value.answer.category.isEmpty }
            .mapValues { AIPolicy.Asked(at: Date(), claude: $0.source != "iPhone") })
        await ctx.perform {
            guard let hh = try? ctx.existingObject(with: h.objectID) as? Household else { return }
            let categorizer = Categorizer(household: hh, ctx: ctx)
            for g in pending.groups {
                for id in g.txnIDs {
                    if let t = try? ctx.existingObject(with: id) as? Txn, !t.categoryLocked { categorizer.categorize(t) }
                }
            }
            // The answers above may have refiled payments already matched to a card.
            Categorizer.fileCardPayments(household: hh, ctx: ctx)
            SyncEngine.save(ctx)
        }
    }
}

// MARK: - Review screen

struct AIReviewView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx

    struct Proposal: Identifiable {
        let group: AICategorizer.Group
        var suggested: String
        let confidence: String
        let source: String
        var accepted = true
        var id: String { group.id }
    }

    @State private var groups: [AICategorizer.Group] = []
    @State private var found: [String: AICategorizer.Suggestion] = [:]
    @State private var proposals: [Proposal] = []
    @State private var examples: [Categorizer.Example] = []
    @State private var total = 0
    @State private var done = 0
    @State private var phase = ""
    @State private var running = false
    @State private var loaded = false
    @State private var scanTask: Task<Void, Never>?
    @State private var error: String?
    @State private var appliedCount: Int?

    private var categoryNames: [String] { AICategorizer.categoryInfo(household).map(\.name) }
    private var pending: (onDevice: Int, claude: Int) { AICategorizer.pending(groups, found) }
    private var started: Bool { !found.isEmpty }
    private var complete: Bool { started && pending.onDevice == 0 && pending.claude == 0 }

    var body: some View {
        List {
            if !running {
                Section {
                    if !started {
                        Text("Checks the merchants you haven't categorized yourself, including categories imported from Monarch, and suggests changes where one looks wrong. Anything you've categorized in this app, or have a rule for, is left alone. Nothing changes until you apply.")
                        Button("Scan \(groups.count) merchants") { start() }
                            .disabled(!AICategorizer.canRun || !loaded)
                    } else if !complete {
                        let left = pending.onDevice + pending.claude
                        Text("Scan paused with \(left) of \(groups.count) merchants to go. It picks up where it stopped.")
                        Button("Resume scan") { start() }
                            .disabled(!AICategorizer.canRun)
                    } else {
                        Text("Scan finished. Suggestions stay here until you apply or skip them.")
                        Button("Check new merchants") { start() }
                    }
                    if started {
                        Button("Start over", role: .destructive) {
                            AICategorizer.clearScan()
                            found = [:]
                            proposals = []
                            appliedCount = nil
                        }
                    }
                    Text(OnDeviceCategorizer.statusText).font(.footnote).foregroundStyle(.secondary)
                    if !AICategorizer.canRun {
                        Text("Turn on Apple Intelligence, or add an Anthropic API key in Settings.").foregroundStyle(.orange)
                    }
                } footer: {
                    Text(AICategorizer.apiKey == nil
                         ? "Runs entirely on your iPhone and can take a while. Only its surest answers are suggested. For better ones, add an Anthropic API key in Settings."
                         : "Your iPhone checks each merchant first, which can take a while. Claude then checks the ones it isn't sure about or would change. Claude sees names and descriptions with numbers removed, the current category, and examples of how you file other merchants. Money coming in, checks and anything through PayPal, Venmo or Zelle stay on the phone.")
                }
            }
            if running {
                Section {
                    ProgressView(value: Double(done), total: Double(max(total, 1))) {
                        Text("\(phase): \(done) of \(total) merchants")
                    }
                    Text("The screen stays on until the scan finishes; keep the app open. If it's interrupted, progress is saved.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Pause", role: .cancel) { scanTask?.cancel() }
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
            if let appliedCount {
                Section { Label("Updated \(appliedCount) transactions.", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            if complete && proposals.isEmpty && appliedCount == nil && !running {
                Section { Text("No changes suggested.") }
            }
            if !proposals.isEmpty {
                Section {
                    HStack {
                        Button("Select all") { setAll(true) }
                        Spacer()
                        Button("Select none") { setAll(false) }
                    }
                    .buttonStyle(.borderless)
                } footer: {
                    Text("Tap a suggestion to pick a different category. Applying marks these as yours, so future transactions from the same merchants follow along. Swipe to skip one for good.")
                }
                proposalSection("Not categorized by you", monarch: false,
                                footer: "Filed by the bank, by the AI, or not at all.")
                proposalSection("Imported from Monarch", monarch: true,
                                footer: "Unchecked, since Monarch may be right. If you corrected one of these in this app before December 22, it can still show up here.")
            }
        }
        .navigationTitle("Review with AI")
        .toolbar {
            if !proposals.isEmpty && !running {
                Button("Apply \(proposals.filter(\.accepted).count)") { apply() }
                    .disabled(!proposals.contains(where: \.accepted))
            }
        }
        .task {
            guard !loaded else { return }
            // Not yours: nobody's, or Monarch's and not changed here since.
            let pred = NSPredicate(format: """
                household == %@ AND hidden == NO AND (account == nil OR account.hidden == NO) \
                AND (categoryLocked == NO OR (source == 'monarch' AND (plaidCategory == nil OR plaidCategory != %@)))
                """, household, Txn.yoursMark)
            let categorizer = Categorizer(household: household, ctx: ctx)
            examples = categorizer.examples
            let transfers = Set((household.categories ?? []).filter(\.isTransfer).compactMap(\.name))
            groups = AICategorizer.groups(predicate: pred, ctx: ctx).filter { g in
                if AICategorizer.isMoneyMovement(g) || transfers.contains(g.current ?? "") { return false }
                guard let id = g.txnIDs.first, let t = try? ctx.existingObject(with: id) as? Txn else { return false }
                return !categorizer.decidedByYou(t)
            }
            found = AICategorizer.loadScan()
            rebuildProposals()
            loaded = true
        }
        .onDisappear { scanTask?.cancel() }
    }

    @ViewBuilder private func proposalSection(_ title: String, monarch: Bool, footer: String) -> some View {
        let count = proposals.filter { $0.group.fromMonarch == monarch }.count
        if count > 0 {
            Section {
                ForEach($proposals) { $p in
                    if p.group.fromMonarch == monarch {
                        ProposalRow(proposal: $p, categories: categoryNames)
                            .swipeActions { Button("Skip") { skip(p.id) } }
                    }
                }
            } header: {
                Text("\(title) (\(count))")
            } footer: {
                Text(footer)
            }
        }
    }

    private func setAll(_ on: Bool) {
        for i in proposals.indices { proposals[i].accepted = on }
    }

    private func rebuildProposals() {
        let kept = Dictionary(uniqueKeysWithValues: proposals.map { ($0.id, $0) })
        let cats = AICategorizer.categoryInfo(household)
        proposals = groups.compactMap { g in
            guard let s = found[g.id], s.usable, AICategorizer.improves(s.answer.category, on: g, categories: cats), s.source != "skipped", s.source != "applied" else { return nil }
            // Keep your edits to a row while the scan adds more.
            if let k = kept[g.id] { return k }
            return Proposal(group: g, suggested: s.answer.category, confidence: s.answer.confidence,
                            source: s.source, accepted: s.answer.confidence == "high" && !g.fromMonarch)
        }
        .sorted { $0.group.txnIDs.count > $1.group.txnIDs.count }
    }

    private func start() {
        scanTask = Task { await scan() }
    }

    private func scan() async {
        running = true
        error = nil
        appliedCount = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            running = false
            UIApplication.shared.isIdleTimerDisabled = false
            AICategorizer.saveScan(found)
            rebuildProposals()
        }
        let cats = AICategorizer.categoryInfo(household)
        total = groups.count
        done = groups.count - pending.onDevice
        phase = "Starting"
        do {
            let result = try await AICategorizer.suggest(groups, categories: cats, examples: examples, existing: found, save: { partial in
                found = partial
                AICategorizer.saveScan(partial)
                rebuildProposals()
            }, progress: { p, n, t in
                phase = p; done = n; total = t
            })
            found = result
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func skip(_ id: String) {
        if let s = found[id] { found[id] = AICategorizer.Suggestion(answer: s.answer, source: "skipped") }
        AICategorizer.saveScan(found)
        proposals.removeAll { $0.id == id }
    }

    private func apply() {
        let byName = Dictionary((household.categories ?? []).sorted { $0.sortOrder < $1.sortOrder }
            .compactMap { c in c.name.map { ($0, c) } }, uniquingKeysWith: { first, _ in first })
        var n = 0
        for p in proposals where p.accepted {
            guard let c = byName[p.suggested] else { continue }
            for id in p.group.txnIDs {
                if let t = try? ctx.existingObject(with: id) as? Txn, !t.isYours {
                    t.category = c
                    t.markAsYours()
                    n += 1
                }
            }
            // Remember it's handled, so it doesn't come back after a rescan.
            if let s = found[p.id] {
                found[p.id] = AICategorizer.Suggestion(
                    answer: AICategorizer.Answer(i: 0, category: p.suggested, confidence: s.answer.confidence), source: "applied")
            }
        }
        Persistence.shared.save()
        AICategorizer.saveScan(found)
        proposals.removeAll { $0.accepted }
        appliedCount = n
    }
}

private struct ProposalRow: View {
    @Binding var proposal: AIReviewView.Proposal
    let categories: [String]

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button { proposal.accepted.toggle() } label: {
                Image(systemName: proposal.accepted ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(proposal.accepted ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(proposal.group.merchant).font(.headline).lineLimit(1)
                    Spacer()
                    Text("\(proposal.group.txnIDs.count)×").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text(proposal.group.current ?? "Uncategorized").strikethrough().foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $proposal.suggested) {
                        ForEach(categories, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .onChange(of: proposal.suggested) { _, _ in proposal.accepted = true }
                }
                .font(.subheadline)
                if let d = proposal.group.descriptions.first, d != proposal.group.merchant {
                    Text(d).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(proposal.source).font(.caption2).foregroundStyle(.secondary)
                    if proposal.confidence != "high" {
                        Text("Less sure").font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
        }
    }
}
