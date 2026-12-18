import CoreData
import SwiftUI
import WebKit

/// Home value for a manual "Property" account, from three places:
/// - Zillow's Zestimate or Redfin's Estimate, read off the listing page you
///   open in the app (on demand; neither site has a public API)
/// - RentCast's value estimate (official API, free plan of 50 requests a
///   month), refreshed automatically about once a month
///
/// The settings (links, address, last update) live in iCloud Keychain next to
/// the bank keys, so they sync to your devices without changing the shared
/// database. The value itself is an ordinary balance update, so everyone in
/// the household sees it.
enum HomeValue {
    struct Config: Codable, Equatable {
        var zillowURL = ""
        var redfinURL = ""
        var address = ""
        var lastSource: String?
        var lastUpdate: Date?
        var lastRentCast: Date?
    }

    static let rentCastKeyName = "rentcast.key"
    static var rentCastKey: String? { Keychain.get(rentCastKeyName).flatMap { $0.isEmpty ? nil : $0 } }

    private static func keyName(_ id: UUID) -> String { "homeValue.\(id.uuidString)" }

    static func config(for account: Account) -> Config {
        guard let id = account.id, let json = Keychain.get(keyName(id)),
              let c = try? JSONDecoder().decode(Config.self, from: Data(json.utf8)) else { return Config() }
        return c
    }

    static func save(_ c: Config, for account: Account) {
        guard let id = account.id, let data = try? JSONEncoder().encode(c) else { return }
        Keychain.set(String(data: data, encoding: .utf8), for: keyName(id))
    }

    /// Saves an estimate as today's balance and remembers where it came from.
    @MainActor
    static func apply(_ value: Double, source: String, to account: Account) {
        guard let ctx = account.managedObjectContext else { return }
        SyncEngine.recordBalance(value, asOf: Date(), for: account, ctx: ctx)
        var c = config(for: account)
        c.lastSource = source
        c.lastUpdate = Date()
        if source == "RentCast" { c.lastRentCast = Date() }
        save(c, for: account)
        Persistence.shared.save()
    }

    // MARK: RentCast

    enum RentCastError: LocalizedError {
        case noKey, noAddress, http(Int, String), noValue
        var errorDescription: String? {
            switch self {
            case .noKey: return "Add your RentCast API key first."
            case .noAddress: return "Add the home's street address first."
            case .http(401, _): return "RentCast didn't accept the API key."
            case .http(404, _): return "RentCast couldn't find that address. Try writing it like \"1234 Main St NW, Washington, DC 20016\"."
            case .http(429, _): return "Over RentCast's monthly limit. Try again next month."
            case .http(let code, let body): return "RentCast error \(code): \(body.prefix(150))"
            case .noValue: return "RentCast returned no estimate for that address."
            }
        }
    }

    private struct AVM: Decodable {
        let price: Double?
    }

    static func rentCastEstimate(address: String) async throws -> Double {
        guard let key = rentCastKey else { throw RentCastError.noKey }
        let addr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addr.isEmpty else { throw RentCastError.noAddress }
        var comps = URLComponents(string: "https://api.rentcast.io/v1/avm/value")!
        comps.queryItems = [URLQueryItem(name: "address", value: addr),
                            URLQueryItem(name: "compCount", value: "5")]
        var req = URLRequest(url: comps.url!)
        req.setValue(key, forHTTPHeaderField: "X-Api-Key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw RentCastError.http(status, String(data: data, encoding: .utf8) ?? "") }
        guard let price = try JSONDecoder().decode(AVM.self, from: data).price, price > 0 else {
            throw RentCastError.noValue
        }
        return price
    }

    /// Called after each bank sync: refreshes any home whose RentCast value
    /// is more than 4 weeks old. One request per home per month.
    @MainActor
    static func refreshIfDue(household h: Household) async {
        guard rentCastKey != nil else { return }
        for a in h.accounts ?? [] where a.accountKind == .property && a.source == "manual" {
            let c = config(for: a)
            guard !c.address.isEmpty else { continue }
            if let last = c.lastRentCast, Date().timeIntervalSince(last) < 28 * 86_400 { continue }
            // Mark the attempt first, so a failure doesn't retry on every sync.
            var tried = c
            tried.lastRentCast = Date()
            save(tried, for: a)
            if let value = try? await rentCastEstimate(address: c.address) {
                apply(value, source: "RentCast", to: a)
            }
        }
    }

    // MARK: Reading Zillow / Redfin pages

    enum Site: String, Identifiable {
        case zillow = "Zillow", redfin = "Redfin"
        var id: String { rawValue }
        var estimateName: String { self == .zillow ? "Zestimate" : "Redfin Estimate" }

        /// Finds the estimate in the page's HTML and text. Pages change, so
        /// this tries the embedded data first and then the visible text.
        var script: String {
            let patterns: [String]
            switch self {
            case .zillow:
                patterns = [#""zestimate"\s*:\s*(\d{5,})"#, #"Zestimate[^$]{0,120}\$\s?([\d,]{5,})"#]
            case .redfin:
                patterns = [#""predictedValue"\s*:\s*([\d.]{5,})"#, #"Redfin Estimate[^$]{0,160}\$\s?([\d,]{5,})"#]
            }
            let js = patterns.map { "new RegExp(\(jsString($0)))" }.joined(separator: ", ")
            return """
            (function() {
              const sources = [document.documentElement.innerHTML, document.body ? document.body.innerText : ""];
              const res = [\(js)];
              for (const re of res) {
                for (const s of sources) {
                  const m = s.match(re);
                  if (m) { const v = parseFloat(m[1].replace(/,/g, "")); if (v > 10000) return v; }
                }
              }
              return null;
            })();
            """
        }

        private func jsString(_ s: String) -> String {
            let data = try? JSONSerialization.data(withJSONObject: [s])
            let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
            return String(arr.dropFirst().dropLast())
        }
    }
}

// MARK: - Settings section on the property account

struct HomeValueSection: View {
    @ObservedObject var account: Account
    @State private var config = HomeValue.Config()
    @State private var rentCastKey = HomeValue.rentCastKey ?? ""
    @State private var reading: HomeValue.Site?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        Section {
            if let source = config.lastSource, let d = config.lastUpdate {
                LabeledContent("Last estimate", value: "\(source), \(d.formatted(date: .abbreviated, time: .omitted))")
            }
            TextField("Zillow page link", text: $config.zillowURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            if URL(string: config.zillowURL)?.scheme?.hasPrefix("http") == true {
                Button("Check Zestimate") { reading = .zillow }
            }
            TextField("Redfin page link", text: $config.redfinURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            if URL(string: config.redfinURL)?.scheme?.hasPrefix("http") == true {
                Button("Check Redfin Estimate") { reading = .redfin }
            }
        } header: {
            Text("Home value")
        } footer: {
            Text("Paste the link to your home's page on Zillow or Redfin (Share → Copy Link in their app or browser). \"Check\" opens it here, reads the estimate and asks before saving it.")
        }

        Section {
            TextField("Street address, city, state ZIP", text: $config.address)
                .textInputAutocapitalization(.words)
            SecureField("RentCast API key", text: $rentCastKey)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button {
                updateFromRentCast()
            } label: {
                HStack {
                    Text("Get RentCast estimate now")
                    Spacer()
                    if working { ProgressView() }
                }
            }
            .disabled(working || config.address.isEmpty || rentCastKey.isEmpty)
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Automatic monthly estimate")
        } footer: {
            Text("RentCast's free Developer plan (rentcast.io/api) allows 50 requests a month; this uses about one a month, after a bank sync. Its estimate comes from its own model, so it won't match Zillow or Redfin exactly.")
        }
        .onAppear { config = HomeValue.config(for: account) }
        .onChange(of: config) { _, new in HomeValue.save(new, for: account) }
        .onChange(of: rentCastKey) { _, new in
            Keychain.set(new.trimmingCharacters(in: .whitespacesAndNewlines), for: HomeValue.rentCastKeyName)
        }
        .sheet(item: $reading, onDismiss: { config = HomeValue.config(for: account) }) { site in
            EstimateReaderSheet(site: site,
                                url: URL(string: site == .zillow ? config.zillowURL : config.redfinURL)!,
                                account: account)
        }
    }

    private func updateFromRentCast() {
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                let value = try await HomeValue.rentCastEstimate(address: config.address)
                HomeValue.apply(value, source: "RentCast", to: account)
                config = HomeValue.config(for: account)
                message = "Updated to \(Money.format(value, cents: false))."
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

// MARK: - Page reader

struct EstimateReaderSheet: View {
    let site: HomeValue.Site
    let url: URL
    @ObservedObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var found: Double?
    @State private var webView = WKWebView()
    @State private var gaveUp = false

    var body: some View {
        NavigationStack {
            WebPage(webView: webView, url: url)
                .safeAreaInset(edge: .bottom) { bar }
                .navigationTitle(site.rawValue)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                }
                .task { await poll() }
        }
    }

    @ViewBuilder private var bar: some View {
        VStack(spacing: 8) {
            if let found {
                Text("\(site.estimateName): \(Money.format(found, cents: false))").font(.headline)
                Button("Use as the home's value") {
                    HomeValue.apply(found, source: site.estimateName, to: account)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            } else if gaveUp {
                Text("Couldn't find the \(site.estimateName) on this page. If the site asked you to prove you're human, do that and it'll keep looking; otherwise use Update balance and type it in.")
                    .font(.footnote).multilineTextAlignment(.center)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Looking for the \(site.estimateName)…").font(.footnote)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    /// Checks the page every couple of seconds, since these sites load the
    /// estimate after the page appears (and may show a robot check first).
    private func poll() async {
        for i in 0..<90 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            if let v = try? await webView.evaluateJavaScript(site.script) as? Double {
                found = v
                return
            }
            if i == 10 { gaveUp = true }
        }
    }
}

private struct WebPage: UIViewRepresentable {
    let webView: WKWebView
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        webView.customUserAgent = nil
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}
