import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple's on-device model (Apple Intelligence, iOS 26+). Free, and nothing
/// leaves the device. Used first; only what it isn't sure about goes to
/// Claude, scrubbed.
enum OnDeviceCategorizer {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// Why it isn't available, for Settings.
    static var statusText: String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return "On-device AI: ready"
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled: return "On-device AI: turn on Apple Intelligence in Settings"
                case .modelNotReady: return "On-device AI: still downloading"
                case .deviceNotEligible: return "On-device AI: not supported on this device"
                @unknown default: return "On-device AI: unavailable"
                }
            }
        }
        #endif
        return "On-device AI: needs iOS 26"
    }

    /// One merchant at a time (the on-device model has a small context).
    static func classify(_ g: AICategorizer.Group, categories: [AICategorizer.CategoryInfo]) async -> AICategorizer.Answer? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard isAvailable else { return nil }
            let names = categories.map(\.name)
            let list = Dictionary(grouping: categories, by: \.group)
                .sorted { (Categorizer.groupOrder.firstIndex(of: $0.key) ?? 99) < (Categorizer.groupOrder.firstIndex(of: $1.key) ?? 99) }
                .map { "\($0.key): " + $0.value.map(\.name).joined(separator: ", ") }
                .joined(separator: "\n")
            let instructions = """
            You categorize a household's bank and credit card transactions. Choose the one category \
            that fits the merchant best from this list:
            \(list)
            Card payments and moves between the household's own accounts are "Credit Card Payment" or \
            "Transfer". Confidence is "high" only if the merchant is clearly recognizable; otherwise \
            "medium" or "low".
            """
            var prompt = "Merchant: \(g.merchant)\n"
            if !g.descriptions.isEmpty { prompt += "Bank descriptions: \(g.descriptions.joined(separator: " | "))\n" }
            prompt += "Typical amount: \(String(format: "%.2f", g.typicalAmount)) (negative = money out)\n"
            prompt += "Account type: \(g.account)\n"
            if let b = g.bankCategory, !b.isEmpty { prompt += "Bank's category: \(b)\n" }

            do {
                let root = DynamicGenerationSchema(name: "Answer", properties: [
                    DynamicGenerationSchema.Property(name: "category",
                                                     schema: DynamicGenerationSchema(name: "Category", anyOf: names)),
                    DynamicGenerationSchema.Property(name: "confidence",
                                                     schema: DynamicGenerationSchema(name: "Confidence", anyOf: ["high", "medium", "low"])),
                ])
                let schema = try GenerationSchema(root: root, dependencies: [])
                // A fresh session per merchant keeps the context small.
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt, schema: schema)
                let category = try response.content.value(String.self, forProperty: "category")
                let confidence = try response.content.value(String.self, forProperty: "confidence")
                return AICategorizer.Answer(i: 0, category: category, confidence: confidence)
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}
