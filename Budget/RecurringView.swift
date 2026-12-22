import CoreData
import SwiftUI

struct RecurringView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @State private var items: [Analytics.Recurring] = []
    @State private var loaded = false
    @ObservedObject private var sync = SyncEngine.shared

    var body: some View {
        NavigationStack {
            List {
                let bills = items.filter { !$0.isIncome }
                let income = items.filter(\.isIncome)
                if loaded && items.isEmpty {
                    ContentUnavailableView("Nothing recurring yet", systemImage: "arrow.triangle.2.circlepath",
                                           description: Text("Bills and subscriptions show up once there are a few months of transactions."))
                }
                if !bills.isEmpty {
                    Section {
                        LabeledContent("About per month") {
                            Text(Money.format(bills.map(\.monthlyCost).reduce(0, +), cents: false)).bold().monospacedDigit()
                        }
                    }
                    Section("Bills & subscriptions") {
                        ForEach(bills) { row($0) }
                    }
                }
                if !income.isEmpty {
                    Section("Income") {
                        ForEach(income) { row($0) }
                    }
                }
            }
            .navigationTitle("Recurring")
            .task(id: sync.lastRun) { reload() }
            .refreshable {
                await SyncEngine.shared.syncAll(force: true)
                reload()
            }
        }
    }

    private func reload() {
        items = Analytics.recurring(household, ctx: ctx)
        loaded = true
    }

    private func row(_ r: Analytics.Recurring) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.name)
                Text("\(r.cadence) · \(r.category ?? "Uncategorized")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Money.format(r.amount)).monospacedDigit()
                    .foregroundStyle(r.isIncome ? Theme.accent : .primary)
                Text("Next \(r.nextDate.formatted(.dateTime.month(.abbreviated).day()))")
                    .font(.caption).foregroundStyle(r.nextDate < Date() ? .orange : .secondary)
            }
        }
        .swipeActions {
            Button("Not recurring", role: .destructive) { dismiss(r) }
        }
    }

    private func dismiss(_ r: Analytics.Recurring) {
        let m = RecurringMark(context: ctx)
        Persistence.shared.assign(m, to: household, in: ctx)
        m.id = UUID()
        m.key = r.key
        m.status = "dismissed"
        m.household = household
        Persistence.shared.save()
        items.removeAll { $0.key == r.key }
    }
}
