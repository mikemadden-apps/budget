import Foundation

/// The rules for what may go to Claude and how often. Kept apart from the
/// rest of the AI code so Checks/main.swift can test them.
enum AIPolicy {
    // MARK: Payments to people

    /// Services people use to pay each other. Many also handle purchases, and
    /// a bank line like "PAYPAL *JOHNSMITH" looks just like "PAYPAL *SPOTIFY",
    /// so anything through them stays on the device.
    private static let services = [
        "zelle", "venmo", "paypal", "pay pal", "pypl", "cash app", "cashapp", "square cash", "apple cash",
        "google pay", "facebook pay", "meta pay", "messenger pay", "popmoney", "xoom", "remitly",
        "western union", "moneygram", "p2p", "person to person", "money sent", "money transfer",
        "check #", "check no", "chk ", "payroll", "direct dep", "transfer to", "transfer from",
    ]
    /// "PP*JOHN SMITH", "SQC*JANE DOE", "CHECK 1234"
    private static let patterns = [#"\bpp\s?\*"#, #"\bsqc\s?\*"#, #"\bche(ck|que)\s+\d"#]

    /// True when any of a merchant's text, or the bank's own category for it
    /// ("TRANSFER_OUT|…"), suggests money going to or from a person.
    static func mayBePersonal(_ texts: [String], bankCategory: String?) -> Bool {
        if (bankCategory ?? "").uppercased().hasPrefix("TRANSFER_") { return true }
        let text = texts.joined(separator: " ").lowercased()
        return services.contains { text.contains($0) }
            || patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: Money moved, not spent

    /// Card payments and transfers, by the bank's label or unmistakable
    /// wording. The AI isn't asked about these: it tends to call them loans
    /// or bills, which would count them as spending.
    static func isMoneyMovement(_ texts: [String], bankCategory: String?) -> Bool {
        let bank = (bankCategory ?? "").uppercased()
        if bank.hasPrefix("TRANSFER_") || bank.contains("CREDIT_CARD_PAYMENT") { return true }
        let text = texts.joined(separator: " ").lowercased()
        return ["credit card payment", "credit crd", "crd autopay", "crd epay", "card pymt", "cardmember serv",
                "autopay payment", "payment thank you", "payment - thank you"].contains { text.contains($0) }
    }

    // MARK: Which answers to use

    /// The phone's model overrates itself, so only its surest answers count.
    static func usable(category: String, confidence: String, fromClaude: Bool) -> Bool {
        !category.isEmpty && (confidence == "high" || (fromClaude && confidence == "medium"))
    }

    /// Categories that say less than others in the same group.
    private static let general: Set<String> = ["Shopping", "Personal", "Miscellaneous", "Other Income", "Uncategorized"]

    struct Kind {
        let name: String
        let group: String
        let isTransfer: Bool
    }

    /// Whether replacing `current` with `suggested` could be an improvement.
    static func worthSuggesting(_ suggested: Kind, over current: Kind?) -> Bool {
        if suggested.name == "Uncategorized" { return false }
        guard let current, current.name != "Uncategorized" else { return true }
        if suggested.name == current.name { return false }
        // Counting a transfer or card payment as spending would double it.
        if current.isTransfer { return false }
        // "Clothing" to "Shopping" loses detail.
        if general.contains(suggested.name) && !general.contains(current.name) { return false }
        return true
    }

    // MARK: Merchants the AI couldn't place

    /// A merchant that was asked about without a confident answer.
    struct Asked: Codable {
        let at: Date
        /// False if only the on-device model was asked.
        let claude: Bool
    }

    static let retryAfter: TimeInterval = 30 * 86_400

    /// Whether to ask about a merchant again: after a month, or sooner if
    /// Claude can now be asked and hasn't been.
    static func shouldAsk(_ asked: Asked?, claudeAvailable: Bool, now: Date = Date()) -> Bool {
        guard let asked else { return true }
        if now.timeIntervalSince(asked.at) > retryAfter { return true }
        return claudeAvailable && !asked.claude
    }
}
