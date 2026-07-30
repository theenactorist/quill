import Foundation
import XCTest

@testable import quill

final class MeetingSummaryTests: XCTestCase {
    func testWritesStructuredJSONAndReadableMarkdown() throws {
        let session = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: session) }

        let summary = MeetingSummary(
            engine: "apple-foundation-models",
            model: "system-language-model",
            createdAt: "2026-07-29T15:00:00Z",
            overview: "The team agreed on the launch plan.",
            keyPoints: ["The beta is stable."],
            decisions: [
                .init(text: "Launch on Friday.", timestamp: "12:04"),
            ],
            actionItems: [
                .init(
                    task: "Publish release notes.",
                    owner: "Mina",
                    due: "Friday",
                    timestamp: "13:10"
                ),
                .init(
                    task: "Check analytics.",
                    owner: "unknown",
                    due: nil,
                    timestamp: "14:02"
                ),
            ],
            openQuestions: [
                .init(text: "Do we need a status page?", timestamp: "18:31"),
            ]
        )

        try summary.write(to: session)

        let decoded = try JSONDecoder().decode(
            MeetingSummary.self,
            from: Data(
                contentsOf: session.appendingPathComponent("summary.json")
            )
        )
        XCTAssertEqual(decoded, summary)

        let markdown = try String(
            contentsOf: session.appendingPathComponent("summary.md"),
            encoding: .utf8
        )
        XCTAssertTrue(markdown.contains("## Decisions"))
        XCTAssertTrue(markdown.contains("- [12:04] Launch on Friday."))
        XCTAssertTrue(
            markdown.contains(
                "Publish release notes. — Owner: Mina · Due: Friday"
            )
        )
        XCTAssertTrue(markdown.contains("- [14:02] Check analytics."))
        XCTAssertFalse(markdown.contains("Owner: unknown"))
    }

    func testReadsTimedTranscriptSegments() throws {
        let session = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: session) }

        try Data(
            """
            {
              "segments": [
                {
                  "speaker": "me",
                  "start_ms": 1000,
                  "end_ms": 2000,
                  "text": "Let's ship it."
                }
              ]
            }
            """.utf8
        ).write(to: session.appendingPathComponent("transcript.json"))

        let transcript = try SummaryTranscript.read(from: session)
        XCTAssertEqual(transcript.segments.count, 1)
        XCTAssertEqual(transcript.segments[0].speaker, "me")
        XCTAssertEqual(transcript.segments[0].start_ms, 1_000)
        XCTAssertEqual(transcript.segments[0].text, "Let's ship it.")
    }

    func testOnlyExplicitlyOptedInSessionsAutoSummarize() throws {
        let session = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: session) }

        try Data(#"{"summary_requested":true}"#.utf8).write(
            to: session.appendingPathComponent("meta.json")
        )
        XCTAssertTrue(
            SummarizationCoordinator.sessionRequestedSummary(session)
        )

        try Data(#"{"summary_requested":false}"#.utf8).write(
            to: session.appendingPathComponent("meta.json"),
            options: .atomic
        )
        XCTAssertFalse(
            SummarizationCoordinator.sessionRequestedSummary(session)
        )
    }

    func testCompleteSummaryRequiresBothValidArtifacts() throws {
        let session = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: session) }

        let summary = makeSummary()
        let jsonURL = session.appendingPathComponent("summary.json")
        let markdownURL = session.appendingPathComponent("summary.md")

        try JSONEncoder().encode(summary).write(to: jsonURL)
        XCTAssertFalse(
            SummarizationCoordinator.hasCompleteSummary(session)
        )

        try Data("  \n".utf8).write(to: markdownURL)
        XCTAssertFalse(
            SummarizationCoordinator.hasCompleteSummary(session)
        )

        try Data(summary.renderedMarkdown.utf8).write(to: markdownURL)
        XCTAssertTrue(
            SummarizationCoordinator.hasCompleteSummary(session)
        )

        try Data("{not-json".utf8).write(
            to: jsonURL,
            options: .atomic
        )
        XCTAssertFalse(
            SummarizationCoordinator.hasCompleteSummary(session)
        )

        try FileManager.default.removeItem(at: jsonURL)
        XCTAssertFalse(
            SummarizationCoordinator.hasCompleteSummary(session)
        )
    }

    func testCachedSummaryRepairsMissingMarkdownWithoutUsingModel()
        async throws
    {
        let session = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: session) }

        let summary = makeSummary()
        try JSONEncoder().encode(summary).write(
            to: session.appendingPathComponent("summary.json")
        )

        let coordinator = SummarizationCoordinator(enabled: true)
        let repaired = try await coordinator.summarize(session: session)

        XCTAssertEqual(repaired, summary)
        XCTAssertEqual(
            try String(
                contentsOf: session.appendingPathComponent("summary.md"),
                encoding: .utf8
            ),
            summary.renderedMarkdown
        )
        XCTAssertTrue(
            SummarizationCoordinator.hasCompleteSummary(session)
        )
    }

    @available(macOS 26.0, *)
    func testGroundingDropsInventedTasksOwnersDatesAndTimestamps() {
        let notes = ModelMeetingNotes(
            overview: "The team reviewed the meeting-note layout.",
            keyPoints: [
                .init(
                    text: "It's a problem, it's a user, I don't know.",
                    timestamp: "0:00"
                ),
                .init(
                    text: "Speaker labels should be easy to scan.",
                    timestamp: "0:07"
                ),
            ],
            decisions: [],
            actionItems: [
                .init(
                    task: "Implement the meeting-note layout.",
                    owner: "You",
                    due: "2025-01-01",
                    timestamp: "2025-01-01T00:00:00",
                    evidence: "Let's verify the layout."
                ),
            ],
            openQuestions: []
        )
        let transcript = SummaryTranscript(
            segments: [
                .init(
                    speaker: "me",
                    start_ms: 0,
                    end_ms: 5_000,
                    text:
                        "It's a problem, it's a user, I don't know. "
                        + "Let's verify the meeting-note layout."
                ),
                .init(
                    speaker: "them",
                    start_ms: 7_000,
                    end_ms: 12_000,
                    text: "Speaker labels should be easy to scan."
                ),
            ]
        )

        let summary = notes.groundedMeetingSummary(transcript: transcript)
        XCTAssertEqual(summary.keyPoints, [
            "Speaker labels should be easy to scan.",
        ])
        XCTAssertTrue(summary.actionItems.isEmpty)
    }

    @available(macOS 26.0, *)
    func testGroundingKeepsOnlyExplicitActionMetadata() {
        let notes = ModelMeetingNotes(
            overview: "The release notes need to be published.",
            keyPoints: [],
            decisions: [],
            actionItems: [
                .init(
                    task: "Publish the release notes by Friday.",
                    owner: "You",
                    due: "Friday",
                    timestamp: "1:05",
                    evidence: "I'll publish the release notes by Friday."
                ),
            ],
            openQuestions: []
        )
        let transcript = SummaryTranscript(
            segments: [
                .init(
                    speaker: "me",
                    start_ms: 65_000,
                    end_ms: 70_000,
                    text: "I'll publish the release notes by Friday."
                ),
            ]
        )

        let summary = notes.groundedMeetingSummary(transcript: transcript)
        XCTAssertEqual(summary.actionItems.count, 1)
        XCTAssertEqual(summary.actionItems[0].owner, "You")
        XCTAssertEqual(summary.actionItems[0].due, "Friday")
        XCTAssertEqual(summary.actionItems[0].timestamp, "1:05")
    }

    private func makeSummary() -> MeetingSummary {
        MeetingSummary(
            engine: "apple-foundation-models",
            model: "system-language-model",
            createdAt: "2026-07-30T20:00:00Z",
            overview: "The team reviewed the release.",
            keyPoints: ["The beta is ready."],
            decisions: [],
            actionItems: [],
            openQuestions: []
        )
    }
}
