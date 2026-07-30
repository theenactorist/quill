import Foundation

/// Runs the configured post-transcription summary stage. This coordinator has
/// no network client and deliberately exposes no cloud fallback: the Apple
/// system language model is the complete privacy boundary for summarization.
actor SummarizationCoordinator {
    nonisolated let enabled: Bool

    init(enabled: Bool = Config.summarizationEnabled()) {
        self.enabled = enabled
    }

    /// Summarize a newly completed session only when that session captured the
    /// opt-in flag at recording start.
    func summarizeIfRequested(session: URL) async throws -> MeetingSummary? {
        guard enabled, Self.sessionRequestedSummary(session) else {
            return nil
        }
        return try await summarize(session: session)
    }

    /// Summarize one session, regardless of its recorded opt-in flag. Used by
    /// the explicit CLI command for deliberate historical backfills.
    func summarize(session: URL, force: Bool = false) async throws
        -> MeetingSummary
    {
        let summaryURL = session.appendingPathComponent("summary.json")
        if !force,
            let data = try? Data(contentsOf: summaryURL),
            let existing = try? JSONDecoder().decode(
                MeetingSummary.self,
                from: data
            )
        {
            let markdownURL = session.appendingPathComponent("summary.md")
            let markdown = try? String(
                contentsOf: markdownURL,
                encoding: .utf8
            )
            if markdown?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty != false {
                try existing.write(to: session)
            }
            return existing
        }

        let configured = Config.summarizationEngine()
        if configured != "apple" {
            FileHandle.standardError.write(Data(
                "warning: unknown summarization engine \"\(configured)\" — using Apple\n".utf8
            ))
        }

        let transcript = try SummaryTranscript.read(from: session)
        let summary = try await AppleFoundationSummarizer.summarize(
            transcript: transcript,
            meetingTitle: nil,
            meetingContext: nil
        )
        try summary.write(to: session)
        return summary
    }

    nonisolated static func sessionRequestedSummary(_ session: URL) -> Bool {
        let metaURL = session.appendingPathComponent("meta.json")
        guard
            let data = try? Data(contentsOf: metaURL),
            let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        else { return false }
        return json["summary_requested"] as? Bool == true
    }

    nonisolated static func hasCompleteSummary(_ session: URL) -> Bool {
        let jsonURL = session.appendingPathComponent("summary.json")
        let markdownURL = session.appendingPathComponent("summary.md")
        guard
            let data = try? Data(contentsOf: jsonURL),
            (try? JSONDecoder().decode(MeetingSummary.self, from: data)) != nil,
            let markdown = try? String(
                contentsOf: markdownURL,
                encoding: .utf8
            ),
            !markdown.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
        else { return false }
        return true
    }
}
