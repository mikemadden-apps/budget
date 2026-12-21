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
