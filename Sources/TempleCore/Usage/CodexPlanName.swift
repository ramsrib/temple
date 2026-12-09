import Foundation

/// The name a person knows their Codex plan by, for the usage card's badge.
///
/// Codex reports its plan as the ChatGPT backend's id (`plan_type`), such as
/// `self_serve_business_prolite`. These are the names Codex's own `/status`
/// gives them (`codex-rs/tui/src/subscription.rs`, openai/codex main,
/// 2026-12-09), which match OpenAI's: `prolite` launched as Pro 100, and
/// `business` is an Enterprise plan since Team was renamed Business. An id
/// Codex does not list yet still reads as words, never as the raw id.
public enum CodexPlanName {
    static let names: [String: String] = [
        "free": "Free",
        "go": "Go",
        "plus": "Plus",
        "pro": "Pro 200",
        "prolite": "Pro 100",
        "promax": "Pro 500",
        "team": "Business",
        "self_serve_business_usage_based": "Business",
        "self_serve_business_prolite": "Business Premium",
        "business": "Enterprise",
        "enterprise": "Enterprise",
        "ent26": "Enterprise",
        "hc": "Enterprise",
        "enterprise_cbp_usage_based": "Enterprise",
        "hc_consumption": "Enterprise",
        "law": "Enterprise",
        "finserv": "Enterprise",
        "enterprise_cbp_automation": "Enterprise (Automation)",
        "edu": "Edu",
        "education": "Edu",
        "edu_plus": "Edu Plus",
        "edu_pro": "Edu Pro",
        "sci": "Academic Researchers",
        "sci_plus": "Academic Researchers Plus",
    ]

    /// nil for no plan, or Codex's own "unknown".
    public static func label(for raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let id = raw.lowercased()
        if id == "unknown" { return nil }
        if let name = names[id] { return name }
        // Not known yet: "self serve" is billing, never part of the name.
        var words = id
        if words.hasPrefix("self_serve_") { words.removeFirst("self_serve_".count) }
        return words.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
