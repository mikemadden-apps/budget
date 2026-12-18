import CoreData
import SwiftUI

enum Fetch {
    static func households() -> NSFetchRequest<Household> {
        let r = NSFetchRequest<Household>(entityName: "Household")
        r.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        return r
    }
}

struct RootView: View {
    @FetchRequest(fetchRequest: Fetch.households()) private var households: FetchedResults<Household>

    private var current: Household? {
        households.first(where: { Persistence.shared.isInSharedStore($0) }) ?? households.first
    }

    var body: some View {
        if let h = current {
            MainTabs(household: h)
                .id(h.objectID)
        } else {
            OnboardingView()
        }
    }
}

struct MainTabs: View {
    @ObservedObject var household: Household
    @AppStorage("selectedTab") private var tab = "overview"
    /// Bumped when an account is hidden or shown, so lists refetch.
    @AppStorage("hiddenVersion") private var hiddenVersion = 0

    var body: some View {
        TabView(selection: $tab) {
            Tab("Overview", systemImage: "house", value: "overview") {
                OverviewView(household: household).id(hiddenVersion)
            }
            Tab("Transactions", systemImage: "list.bullet.rectangle", value: "transactions") {
                NavigationStack { TransactionsView(household: household) }.id(hiddenVersion)
            }
            Tab("Budget", systemImage: "chart.pie", value: "budget") {
                BudgetView(household: household).id(hiddenVersion)
            }
            Tab("Recurring", systemImage: "arrow.triangle.2.circlepath", value: "recurring") {
                RecurringView(household: household).id(hiddenVersion)
            }
            Tab("Accounts", systemImage: "building.columns", value: "accounts") {
                AccountsView(household: household)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .task { SyncEngine.shared.syncIfStale() }
    }
}

struct OnboardingView: View {
    @Environment(\.managedObjectContext) private var ctx
    @State private var name = "Our budget"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Budget").font(.largeTitle.bold())
                        Text("Your bank and card transactions, budgets set from what you actually spend, recurring bills and net worth, synced through iCloud with no subscription.")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }
                Section {
                    TextField("Name", text: $name)
                    Button("Create household") { create() }
                        .bold()
                } header: {
                    Text("Start")
                } footer: {
                    Text("Next you'll add your Plaid keys and SimpleFIN token in Settings, link accounts, and import your Monarch history.")
                }
                Section("Joining someone else's?") {
                    Text("Open the invitation link they sent you (in Messages or Mail) on this device. Their household shows up here a moment later; don't create your own.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Welcome")
        }
    }

    private func create() {
        let h = Household(context: ctx)
        if let store = Persistence.shared.privateStore { ctx.assign(h, to: store) }
        h.id = UUID()
        h.name = name.isEmpty ? "Our budget" : name
        h.createdAt = Date()
        Categorizer.seedDefaults(in: h, ctx: ctx)
        Persistence.shared.save()
    }
}
