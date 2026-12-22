import Foundation

/// One thing wrong with a bank connection, in a form short enough to list.
struct ConnectionProblem: Equatable, Identifiable {
    let name: String
    let detail: String
    let needsSignIn: Bool
    /// How many times SimpleFIN reported it (two logins at one place, say).
    var count = 1
    var id: String { name + "|" + detail }

    /// SimpleFIN reports every broken login in one message, a line each:
    /// "Connection to Cenlar may need attention. Auth required"
    static func parseSimpleFIN(_ message: String) -> [ConnectionProblem] {
        var out: [ConnectionProblem] = []
        for raw in message.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let p: ConnectionProblem
            if let start = line.range(of: "Connection to ", options: [.anchored, .caseInsensitive]),
               let end = line.range(of: " may need attention", options: .caseInsensitive),
               start.upperBound < end.lowerBound {
                let name = line[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespaces)
                let rest = line[end.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                let auth = rest.lowercased().contains("auth")
                p = ConnectionProblem(name: name, detail: auth ? "Sign in again" : rest.isEmpty ? "May need attention" : rest,
                                      needsSignIn: auth)
            } else {
                p = ConnectionProblem(name: "SimpleFIN", detail: line, needsSignIn: false)
            }
            if let i = out.firstIndex(where: { $0.id == p.id }) { out[i].count += 1 } else { out.append(p) }
        }
        return out
    }

    static func headline(_ problems: [ConnectionProblem]) -> String {
        if problems.count == 1, let p = problems.first {
            return p.needsSignIn ? "\(p.name) needs you to sign in again" : "\(p.name) needs attention"
        }
        return problems.allSatisfy(\.needsSignIn) ? "\(problems.count) connections need you to sign in again"
                                                  : "\(problems.count) connections need attention"
    }
}
