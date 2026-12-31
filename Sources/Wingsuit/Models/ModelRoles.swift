import Foundation

/// What actually ran on the last task. A resident model need not have taken part.
/// Keep this in memory. A model-status query must not replace the task it describes.
struct ModelUsage: Equatable {
    var main: String?
    var fast: String?
    var local = false

    var summary: String? {
        var parts: [String] = []
        if let main { parts.append("Main · \(main)") }
        if let fast { parts.append("Fast · \(fast)") }
        if parts.isEmpty { return local ? "On this Mac, without a model" : nil }
        return parts.joined(separator: "\n")
    }
}

enum ModelQuestion: String {
    case roles, loaded, fit

    @MainActor func localReply(choice: ModelChoice, last: ModelUsage) async -> String {
        let driver = FastModel.selected(for: choice)
        var inventory: [LMStudio.Model]?
        if self != .roles, let host = LocalServer.known.first(where: { $0.name == "LM Studio" }) {
            inventory = try? await LMStudio.models(baseURL: host.baseURL, timeout: 1)
        }
        return reply(choice: choice, driver: driver, last: last, inventory: inventory)
    }

    func reply(choice: ModelChoice?, driver fast: ModelChoice?, last: ModelUsage, inventory: [LMStudio.Model]?) -> String {
        let driver = fast?.model ?? ""
        var lines: [String] = []
        if self == .roles {
            if let last = last.summary { lines.append("Last task\n" + last) }
            if let choice {
                lines.append("\(choice.model) plans tasks and writes replies.")
                let duties = choice.provider.onDevice && fast?.provider.onDevice == true ? "navigation, checks and short notes" : "navigation and checks"
                if let fast { lines.append("\(fast.source) · \(driver) helps with \(duties).") }
                else { lines.append("Fast model is off.") }
            } else { lines.append("Choose a main model in Settings → Models.") }
            return lines.joined(separator: "\n")
        }
        if let fast, !LMStudio.serves(fast), self == .fit {
            return "Fast uses \(fast.model) through \(fast.source). LM Studio’s memory estimate doesn’t cover this pairing."
        }
        guard let inventory else { return "I couldn’t check LM Studio. Open it and refresh Models." }
        let loaded = inventory.filter(\.isLoaded).sorted { $0.key < $1.key }
        lines.append(loaded.isEmpty ? "No models loaded in LM Studio." :
            "Loaded in LM Studio\n" + loaded.map { $0.residentLabel }.joined(separator: "\n"))
        if let choice, let host = fast.flatMap({ FastModel.host(for: $0, planner: choice) }) ?? LocalDriver.host(for: choice),
           LMStudio.serves(host), fast.map({ LMStudio.serves($0) }) ?? true {
            if !choice.provider.onDevice { lines.append("\(choice.model) runs in the cloud.") }
            if !driver.isEmpty || self == .fit {
                let candidates = inventory.filter {
                    $0.canControl && $0.bytes > 0 && $0.bytes < LocalDriver.sizeLimit &&
                    $0.key != host.model && !LocalDriver.isDraft($0.name) && !LocalDriver.isDraft($0.key) &&
                    (driver.isEmpty || driver == $0.key)
                }
                let usable = candidates.filter { LocalDriver.holdReason(host: host, driver: $0.key, models: inventory) == nil }
                if !usable.isEmpty {
                    lines.append("Likely to fit with \(choice.model) for navigation: " +
                        LMStudio.listed(usable.map(\.key).sorted().prefix(4).map { $0 }) + ".")
                } else if !driver.isEmpty, let reason = LocalDriver.holdReason(host: host, driver: driver, models: inventory) {
                    lines.append(reason)
                } else if self == .fit { lines.append("No suitable small driver found for this setup.") }
            }
        } else if self == .fit {
            lines.append("Select a main model that can use an LM Studio driver.")
        }
        return lines.joined(separator: "\n")
    }
}

extension LMStudio.Model {
    var residentLabel: String {
        let size = sizeText.isEmpty ? "" : " · \(sizeText)"
        let copies = loaded.count > 1 ? " × \(loaded.count)" : ""
        return key + size + copies
    }
}
