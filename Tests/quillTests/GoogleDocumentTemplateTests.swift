import Foundation
import XCTest

@testable import quill

final class GoogleDocumentTemplateTests: XCTestCase {
    func testBuildsSeparateSummaryAndTranscriptTabs() {
        let template = GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: "Weekly product review",
                startedAt: Date(timeIntervalSince1970: 2_000_000_000),
                location: "Google Meet",
                meetingContext: "Review launch readiness.",
                summary: """
                # Summary

                The launch remains on track.

                ## Decisions

                - [1:05] Ship on Friday.
                """,
                transcriptSegments: [
                    .init(
                        speaker: "me",
                        start_ms: 0,
                        end_ms: 2_000,
                        text: "Let's start with the launch."
                    ),
                    .init(
                        speaker: "them",
                        start_ms: 65_000,
                        end_ms: 68_000,
                        text: "The launch remains on track."
                    ),
                ],
                fallbackTranscript: "unused",
                marker: "Quill export v2: test-session"
            )
        )

        let summary = template.summaryTab
        XCTAssertTrue(summary.text.hasPrefix("Weekly product review\n"))
        XCTAssertTrue(summary.text.contains("Google Meet"))
        XCTAssertTrue(summary.text.contains("Meeting context\n"))
        XCTAssertTrue(summary.text.contains("Summary\n"))
        XCTAssertTrue(summary.text.contains("The launch remains on track."))
        XCTAssertFalse(summary.text.contains("# Summary"))
        XCTAssertFalse(summary.text.contains("## Decisions"))
        XCTAssertTrue(summary.text.contains("Decisions\n"))
        XCTAssertTrue(summary.text.contains("• [1:05] Ship on Friday."))
        XCTAssertFalse(summary.text.contains("0:00  You\n"))
        XCTAssertTrue(summary.text.contains("audio processed locally"))

        let transcript = template.transcriptTab
        XCTAssertTrue(transcript.text.hasPrefix("Weekly product review\n"))
        XCTAssertTrue(transcript.text.contains("Transcript\n"))
        XCTAssertTrue(transcript.text.contains("0:00  You\n"))
        XCTAssertTrue(transcript.text.contains("1:05  Others\n"))
        XCTAssertFalse(transcript.text.contains("The launch remains on track.\n\nDecisions"))
        XCTAssertFalse(transcript.text.contains("Meeting context\n"))
        XCTAssertTrue(transcript.text.contains("audio processed locally"))

        XCTAssertNotEqual(summary.marker, transcript.marker)
        XCTAssertTrue(summary.text.hasSuffix("\(summary.marker)\n"))
        XCTAssertTrue(transcript.text.hasSuffix("\(transcript.marker)\n"))
    }

    func testEveryStyleRangeUsesValidUTF16DocumentIndices() throws {
        let template = GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: "Café planning 🪶",
                startedAt: Date(timeIntervalSince1970: 2_000_000_000),
                location: nil,
                meetingContext: nil,
                summary: nil,
                transcriptSegments: [
                    .init(
                        speaker: "me",
                        start_ms: 0,
                        end_ms: 1_000,
                        text: "Emoji 👍 and accents remain aligned."
                    ),
                ],
                fallbackTranscript: "unused",
                marker: "Quill export v2: utf16"
            )
        )
        for tab in [template.summaryTab, template.transcriptTab] {
            let documentEnd = 1 + tab.text.utf16.count
            for request in tab.styleRequests {
                let operation = try XCTUnwrap(
                    request.values.first as? [String: Any]
                )
                let range = try XCTUnwrap(
                    operation["range"] as? [String: Any]
                )
                let start = try XCTUnwrap(range["startIndex"] as? Int)
                let end = try XCTUnwrap(range["endIndex"] as? Int)
                XCTAssertGreaterThanOrEqual(start, 1)
                XCTAssertGreaterThan(end, start)
                XCTAssertLessThanOrEqual(end, documentEnd)
            }
        }
        XCTAssertTrue(JSONSerialization.isValidJSONObject([
            "requests":
                template.summaryTab.styleRequests
                + template.transcriptTab.styleRequests,
        ]))
    }

    func testEveryWriteTargetsItsDocumentTab() throws {
        let template = GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: "Targeting",
                startedAt: Date(timeIntervalSince1970: 2_000_000_000),
                location: nil,
                meetingContext: nil,
                summary: "A grounded summary.",
                transcriptSegments: [
                    .init(
                        speaker: "me",
                        start_ms: 0,
                        end_ms: 1_000,
                        text: "A transcript line."
                    ),
                ],
                fallbackTranscript: "unused",
                marker: "Quill export v2: targeting"
            )
        )

        let summaryRequests = template.summaryTab.requests(
            tabID: "summary-tab"
        )
        XCTAssertEqual(
            summaryRequests.count,
            template.summaryTab.styleRequests.count + 1
        )
        try assertRequests(
            summaryRequests,
            targetTabID: "summary-tab"
        )
        let transcriptRequests = template.transcriptTab.requests(
            tabID: "transcript-tab"
        )
        XCTAssertEqual(
            transcriptRequests.count,
            template.transcriptTab.styleRequests.count + 1
        )
        try assertRequests(
            transcriptRequests,
            targetTabID: "transcript-tab"
        )
    }

    func testFallbackTranscriptDropsRedundantMarkdownHeading() {
        let template = GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: "Fallback",
                startedAt: Date(timeIntervalSince1970: 2_000_000_000),
                location: nil,
                meetingContext: nil,
                summary: nil,
                transcriptSegments: [],
                fallbackTranscript: """
                # old-session

                engine: parakeet (v2)

                The readable fallback transcript.
                """,
                marker: "Quill export v2: fallback"
            )
        )

        XCTAssertFalse(template.transcriptTab.text.contains("# old-session"))
        XCTAssertFalse(template.transcriptTab.text.contains("engine: parakeet"))
        XCTAssertTrue(
            template.transcriptTab.text.contains(
                "The readable fallback transcript."
            )
        )
    }

    func testMissingSummaryGetsExplicitPlaceholder() {
        let template = GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: "No summary",
                startedAt: Date(timeIntervalSince1970: 2_000_000_000),
                location: nil,
                meetingContext: nil,
                summary: nil,
                transcriptSegments: [],
                fallbackTranscript: "Transcript.",
                marker: "Quill export v2: no-summary"
            )
        )

        XCTAssertTrue(
            template.summaryTab.text.contains(
                "No reliable on-device summary was available."
            )
        )
        XCTAssertFalse(
            template.transcriptTab.text.contains(
                "No reliable on-device summary was available."
            )
        )
    }

    private func assertRequests(
        _ requests: [[String: Any]],
        targetTabID: String
    ) throws {
        XCTAssertFalse(requests.isEmpty)
        for request in requests {
            let operation = try XCTUnwrap(
                request.values.first as? [String: Any]
            )
            if let location = operation["location"] as? [String: Any] {
                XCTAssertEqual(location["tabId"] as? String, targetTabID)
            } else {
                let range = try XCTUnwrap(
                    operation["range"] as? [String: Any]
                )
                XCTAssertEqual(range["tabId"] as? String, targetTabID)
            }
        }
    }
}
