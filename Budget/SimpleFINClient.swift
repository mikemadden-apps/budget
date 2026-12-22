import Foundation

/// SimpleFIN Bridge (bridge.simplefin.org): $15/yr for up to 25 institutions.
/// Used here for investments, 529s, the mortgage and anything Plaid's free
/// tier can't fit. Protocol: https://www.simplefin.org/protocol.html
struct SimpleFINClient {
    /// e.g. https://user:pass@bridge.simplefin.org/simplefin
    let accessURL: String

    enum SFError: LocalizedError {
        case badToken, badAccessURL, http(Int, String)
        var errorDescription: String? {
            switch self {
            case .badToken: return "That doesn't look like a SimpleFIN Setup Token. Copy it again from bridge.simplefin.org."
            case .badAccessURL: return "The saved SimpleFIN access link is invalid. Remove this connection and add it again."
            case .http(let code, let body):
                if code == 403 { return "SimpleFIN refused access (403). The token may have been used already or revoked; make a new Setup Token." }
                return "SimpleFIN error \(code): \(body.prefix(200))"
            }
        }
    }

    /// Exchanges a one-time Setup Token for a permanent access URL.
    static func claim(setupToken: String) async throws -> String {
        let trimmed = setupToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed),
              let claim = String(data: data, encoding: .utf8),
              let url = URL(string: claim.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https" else { throw SFError.badToken }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        let (body, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard status == 200, text.hasPrefix("https://") else { throw SFError.http(status, text) }
        return text
    }

    struct Org: Decodable { let name: String?; let domain: String? }

    struct SFTransaction: Decodable {
        let id: String
        let posted: Double
        let amount: String
        let description: String?
        let payee: String?
        let memo: String?
        let pending: Bool?
        let transactedAt: Double?

        enum CodingKeys: String, CodingKey {
            case id, posted, amount, description, payee, memo, pending
            case transactedAt = "transacted_at"
        }
    }

    struct SFAccount: Decodable {
        let id: String
        let name: String
        let org: Org
        let currency: String?
        let balance: String
        let balanceDate: Double?
        let transactions: [SFTransaction]?

        enum CodingKeys: String, CodingKey {
            case id, name, org, currency, balance, transactions
            case balanceDate = "balance-date"
        }
    }

    struct AccountSet: Decodable {
        let errors: [String]
        let accounts: [SFAccount]
    }

    struct Window: Equatable {
        let start: Date
        /// Not included; nil = up to now.
        let end: Date?
    }

    /// The date ranges to ask for. Normally the last sync plus a week of
    /// overlap for late postings. When a bank's connection breaks, its balance
    /// date stops moving, so going back to the oldest one picks up whatever
    /// was missed once it's fixed. `balanceDates` are those of the accounts
    /// that bring in transactions (nil = unknown, so go back all the way).
    ///
    /// SimpleFIN allows 90 days per request and reports a notice as an error
    /// above 45, so longer spans are split.
    static func windows(lastSync: Date?, balanceDates: [Date?], now: Date = Date()) -> [Window] {
        let day: TimeInterval = 86_400
        let piece = 44 * day
        let oldest = now.addingTimeInterval(-2 * piece)
        var start = oldest
        if let lastSync {
            let from = balanceDates.map { $0 ?? oldest }.reduce(lastSync, min)
            start = max(oldest, from.addingTimeInterval(-7 * day))
        }
        var out: [Window] = []
        while now.timeIntervalSince(start) > piece {
            let end = start.addingTimeInterval(piece)
            out.append(Window(start: start, end: end))
            start = end
        }
        out.append(Window(start: start, end: nil))
        return out
    }

    /// Accounts with balances, and transactions posted from `since` up to
    /// `until` (nil `since` = balances only).
    func accounts(since: Date?, until: Date? = nil) async throws -> AccountSet {
        guard var comps = URLComponents(string: accessURL),
              let user = comps.user, let pass = comps.password else { throw SFError.badAccessURL }
        comps.user = nil
        comps.password = nil
        comps.path += "/accounts"
        if let since {
            var items = [URLQueryItem(name: "start-date", value: String(Int(since.timeIntervalSince1970)))]
            if let until { items.append(URLQueryItem(name: "end-date", value: String(Int(until.timeIntervalSince1970)))) }
            comps.queryItems = items
        } else {
            comps.queryItems = [URLQueryItem(name: "balances-only", value: "1")]
        }
        guard let url = comps.url else { throw SFError.badAccessURL }
        var req = URLRequest(url: url)
        let auth = Data("\(user):\(pass)".utf8)
            .base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 90
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw SFError.http(status, String(data: data, encoding: .utf8) ?? "") }
        return try JSONDecoder().decode(AccountSet.self, from: data)
    }
}

extension SimpleFINClient.SFAccount {
    var balanceValue: Double { Double(balance) ?? 0 }

    /// Best guess at what kind of account this is; you can change it in the app.
    var guessedKind: AccountKind {
        let n = (name + " " + (org.name ?? "")).lowercased()
        let investmentWords = ["529", "ira", "401", "403", "brokerage", "utma", "ugma", "roth", "college",
                               "retirement", "investment", "hsa", "vanguard", "fidelity", "schwab"]
        if ["mortgage", "loan", "heloc", "line of credit", "auto", "lease", "cenlar", "credit"].contains(where: n.contains),
           balanceValue <= 0 || n.contains("mortgage") {
            return .loan
        }
        if investmentWords.contains(where: n.contains) { return .investment }
        if n.contains("card") { return .credit }
        if balanceValue < 0 { return .loan }
        return .cash
    }
}
