import Foundation

/// Talks to Plaid directly from the app with your own client ID and secret
/// (kept in iCloud Keychain). Fine for a personal app; never ship this
/// pattern to other people.
struct PlaidClient {
    let clientID: String
    let secret: String
    let environment: String

    static func fromKeychain() -> PlaidClient? {
        guard let id = Keychain.get(Keychain.plaidClientID), !id.isEmpty,
              let secret = Keychain.get(Keychain.plaidSecret), !secret.isEmpty else { return nil }
        return PlaidClient(clientID: id, secret: secret,
                           environment: Keychain.get(Keychain.plaidEnvironment) ?? "production")
    }

    var isProduction: Bool { environment != "sandbox" }
    private var baseURL: URL {
        URL(string: isProduction ? "https://production.plaid.com" : "https://sandbox.plaid.com")!
    }

    struct PlaidError: LocalizedError, Decodable {
        let errorType: String?
        let errorCode: String?
        let errorMessage: String?
        let displayMessage: String?
        var errorDescription: String? {
            displayMessage ?? errorMessage ?? errorCode ?? "Plaid error"
        }
        var needsReconnect: Bool {
            ["ITEM_LOGIN_REQUIRED", "PENDING_EXPIRATION", "ACCESS_NOT_GRANTED", "NO_ACCOUNTS",
             "INSUFFICIENT_CREDENTIALS", "USER_PERMISSION_REVOKED"].contains(errorCode ?? "")
        }
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private func post<T: Decodable>(_ path: String, _ body: [String: Any]) async throws -> T {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload = body
        payload["client_id"] = clientID
        payload["secret"] = secret
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        req.timeoutInterval = 60
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status >= 400 {
            if let err = try? Self.decoder.decode(PlaidError.self, from: data) { throw err }
            throw PlaidError(errorType: nil, errorCode: "HTTP_\(status)",
                             errorMessage: String(data: data, encoding: .utf8), displayMessage: nil)
        }
        return try Self.decoder.decode(T.self, from: data)
    }

    // MARK: Link

    private struct LinkTokenResponse: Decodable { let linkToken: String }

    /// A token to open Plaid Link. Pass `accessToken` to reconnect an existing
    /// login ("update mode"), which doesn't use up a new Trial slot.
    func createLinkToken(accessToken: String? = nil) async throws -> String {
        var body: [String: Any] = [
            "client_name": "Budget",
            "user": ["client_user_id": "budget-household-owner"],
            "country_codes": ["US"],
            "language": "en",
        ]
        if let accessToken {
            body["access_token"] = accessToken
        } else {
            body["products"] = ["transactions"]
            body["transactions"] = ["days_requested": 730]
        }
        if let redirect = Bundle.main.object(forInfoDictionaryKey: "PlaidRedirectURI") as? String,
           redirect.hasPrefix("https://") {
            body["redirect_uri"] = redirect
        }
        let r: LinkTokenResponse = try await post("link/token/create", body)
        return r.linkToken
    }

    private struct ExchangeResponse: Decodable { let accessToken: String; let itemId: String }

    func exchange(publicToken: String) async throws -> (accessToken: String, itemID: String) {
        let r: ExchangeResponse = try await post("item/public_token/exchange", ["public_token": publicToken])
        return (r.accessToken, r.itemId)
    }

    // MARK: Transactions

    struct Balances: Decodable {
        let current: Double?
        let available: Double?
    }

    struct PlaidAccount: Decodable {
        let accountId: String
        let name: String
        let officialName: String?
        let mask: String?
        let type: String
        let subtype: String?
        let balances: Balances
    }

    struct Category: Decodable {
        let primary: String?
        let detailed: String?
    }

    struct PlaidTxn: Decodable {
        let transactionId: String
        let accountId: String
        let amount: Double
        let date: String
        let authorizedDate: String?
        let name: String?
        let merchantName: String?
        let originalDescription: String?
        let pending: Bool
        let pendingTransactionId: String?
        let personalFinanceCategory: Category?
    }

    struct Removed: Decodable { let transactionId: String }

    struct SyncPage: Decodable {
        let added: [PlaidTxn]
        let modified: [PlaidTxn]
        let removed: [Removed]
        let nextCursor: String
        let hasMore: Bool
        let accounts: [PlaidAccount]?
    }

    func syncPage(accessToken: String, cursor: String?) async throws -> SyncPage {
        var body: [String: Any] = [
            "access_token": accessToken,
            "count": 500,
            "options": ["include_original_description": true],
        ]
        if let cursor, !cursor.isEmpty { body["cursor"] = cursor }
        return try await post("transactions/sync", body)
    }

    private struct AccountsResponse: Decodable { let accounts: [PlaidAccount] }

    /// Cached balances (free; no live Balance call).
    func accounts(accessToken: String) async throws -> [PlaidAccount] {
        let r: AccountsResponse = try await post("accounts/get", ["access_token": accessToken])
        return r.accounts
    }

    private struct ItemResponse: Decodable {
        struct Item: Decodable { let institutionId: String?; let institutionName: String? }
        let item: Item
    }
    private struct InstitutionResponse: Decodable {
        struct Inst: Decodable { let name: String }
        let institution: Inst
    }

    func institutionName(accessToken: String) async -> String? {
        guard let r: ItemResponse = try? await post("item/get", ["access_token": accessToken]) else { return nil }
        if let n = r.item.institutionName { return n }
        guard let id = r.item.institutionId else { return nil }
        let inst: InstitutionResponse? = try? await post("institutions/get_by_id",
                                                         ["institution_id": id, "country_codes": ["US"]])
        return inst?.institution.name
    }

    private struct Empty: Decodable {}

    /// Note: on the Trial plan this does NOT give the slot back.
    func removeItem(accessToken: String) async throws {
        let _: Empty = try await post("item/remove", ["access_token": accessToken])
    }

    /// Sandbox only: makes a test login without going through Link.
    private struct SandboxToken: Decodable { let publicToken: String }
    func sandboxPublicToken() async throws -> String {
        let r: SandboxToken = try await post("sandbox/public_token/create", [
            "institution_id": "ins_109508",
            "initial_products": ["transactions"],
            "options": ["transactions": ["days_requested": 730]],
        ])
        return r.publicToken
    }
}

extension PlaidClient.PlaidAccount {
    var kind: AccountKind {
        switch type {
        case "depository": return .cash
        case "credit": return .credit
        case "loan": return .loan
        case "investment", "brokerage": return .investment
        default: return .other
        }
    }

    /// Plaid reports what you owe on cards and loans as a positive number.
    var signedBalance: Double {
        let v = balances.current ?? balances.available ?? 0
        return kind.isLiability ? -abs(v) : v
    }
}
