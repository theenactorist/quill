import Foundation

struct MeetingSummary: Codable, Equatable, Sendable {
    struct Evidence: Codable, Equatable, Sendable {
        let text: String
        let timestamp: String
    }

    struct ActionItem: Codable, Equatable, Sendable {
        let task: String
        let owner: String?
        let due: String?
        let timestamp: String
    }

    let engine: String
    let model: String
    let createdAt: String
    let overview: String
    let keyPoints: [String]
    let decisions: [Evidence]
    let actionItems: [ActionItem]
    let openQuestions: [Evidence]

    enum CodingKeys: String, CodingKey {
        case engine
        case model
        case createdAt = "created_at"
        case overview
        case keyPoints = "key_points"
        case decisions
        case actionItems = "action_items"
        case openQuestions = "open_questions"
    }

    func write(to session: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // summary.json is the recovery commit marker. Write the human-readable
        // companion first so a crash can never leave a "complete" JSON marker
        // while Google export still sees a missing summary.md.
        try Data(renderedMarkdown.utf8).write(
            to: session.appendingPathComponent("summary.md"),
            options: .atomic
        )
        try encoder.encode(self).write(
            to: session.appendingPathComponent("summary.json"),
            options: .atomic
        )
    }

    var renderedMarkdown: String {
        var lines = ["# Summary", "", overview, ""]
        appendList(title: "Key points", values: keyPoints, to: &lines)
        appendEvidence(title: "Decisions", values: decisions, to: &lines)

        if !actionItems.isEmpty {
            lines += ["## Action items", ""]
            for item in actionItems {
                var details: [String] = []
                if let owner = cleaned(item.owner) {
                    details.append("Owner: \(owner)")
                }
                if let due = cleaned(item.due) {
                    details.append("Due: \(due)")
                }
                let suffix = details.isEmpty
                    ? ""
                    : " — \(details.joined(separator: " · "))"
                lines.append("- [\(item.timestamp)] \(item.task)\(suffix)")
            }
            lines.append("")
        }

        appendEvidence(
            title: "Open questions",
            values: openQuestions,
            to: &lines
        )
        return lines.joined(separator: "\n")
    }

    private func appendList(
        title: String,
        values: [String],
        to lines: inout [String]
    ) {
        guard !values.isEmpty else { return }
        lines += ["## \(title)", ""]
        lines += values.map { "- \($0)" }
        lines.append("")
    }

    private func appendEvidence(
        title: String,
        values: [Evidence],
        to lines: inout [String]
    ) {
        guard !values.isEmpty else { return }
        lines += ["## \(title)", ""]
        lines += values.map { "- [\($0.timestamp)] \($0.text)" }
        lines.append("")
    }

    private func cleaned(_ value: String?) -> String? {
        guard
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty,
            value.lowercased() != "unspecified",
            value.lowercased() != "unknown"
        else { return nil }
        return value
    }
}

struct SummaryTranscript: Decodable, Sendable {
    let segments: [GoogleTranscriptSegment]

    static func read(from session: URL) throws -> SummaryTranscript {
        let url = session.appendingPathComponent("transcript.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SummaryTranscript.self, from: data)
    }
}
