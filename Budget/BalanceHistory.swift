import Foundation

struct BalancePoint: Equatable, Identifiable {
    let day: Date
    let value: Double
    var id: Date { day }
}

/// Adds up several accounts' balance histories into one line.
enum BalanceHistory {
    /// One point per day on which any account has a balance; the others keep
    /// their latest one. An account added partway counts at its first known
    /// balance on the days before, so linking it doesn't look like a gain.
    /// With `from`, the line starts there, at the value carried into that day.
    static func total(_ series: [[BalancePoint]], from: Date? = nil) -> [BalancePoint] {
        let accounts = series.filter { !$0.isEmpty }.map { $0.sorted { $0.day < $1.day } }
        let days = Set(accounts.flatMap { $0.map(\.day) }).sorted()
        var at = Array(repeating: 0, count: accounts.count)
        var out: [BalancePoint] = []
        for day in days {
            var sum = 0.0
            for i in accounts.indices {
                while at[i] + 1 < accounts[i].count, accounts[i][at[i] + 1].day <= day { at[i] += 1 }
                sum += accounts[i][at[i]].value
            }
            out.append(BalancePoint(day: day, value: sum))
        }
        guard let from, let before = out.lastIndex(where: { $0.day < from }) else { return out }
        let rest = Array(out[(before + 1)...])
        if rest.first?.day == from { return rest }
        return [BalancePoint(day: from, value: out[before].value)] + rest
    }

    static func change(_ points: [BalancePoint]) -> Double {
        (points.last?.value ?? 0) - (points.first?.value ?? 0)
    }

    /// Whether some account's history starts later than the line does.
    static func hasLateStart(_ series: [[BalancePoint]], from: Date? = nil) -> Bool {
        let starts = series.compactMap { $0.map(\.day).min() }
        guard let earliest = starts.min(), let latest = starts.max() else { return false }
        return latest > max(earliest, from ?? .distantPast)
    }
}
