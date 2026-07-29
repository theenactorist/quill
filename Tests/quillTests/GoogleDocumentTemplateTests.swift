import Foundation
import XCTest

@testable import quill

final class GoogleDocumentTemplateTests: XCTestCase {
    func testBuildsMeetingLayoutWithSummaryAndSpeakerLabels() {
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
                marker: "Quill session: test-session"
            )
        )

        XCTAssertTrue(template.text.hasPrefix("Weekly product review\n"))
        XCTAssertTrue(template.text.contains("Google Meet"))
        XCTAssertTrue(template.text.contains("Meeting context\n"))
        XCTAssertTrue(template.text.contains("Summary\n"))
        XCTAssertTrue(template.text.contains("The launch remains on track."))
        XCTAssertFalse(template.text.contains("# Summary"))
        XCTAssertFalse(template.text.contains("## Decisions"))
        XCTAssertTrue(template.text.contains("Decisions\n"))
        XCTAssertTrue(template.text.contains("• [1:05] Ship on Friday."))
        XCTAssertTrue(template.text.contains("0:00  You\n"))
        XCTAssertTrue(template.text.contains("1:05  Others\n"))
        XCTAssertTrue(template.text.contains("audio processed locally"))
        XCTAssertTrue(template.text.hasSuffix("Quill session: test-session\n"))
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
                marker: "Quill session: utf16"
            )
        )
        let documentEnd = 1 + template.text.utf16.count

        for request in template.styleRequests {
            let operation = try XCTUnwrap(
                request.values.first as? [String: Any]
            )
            let range = try XCTUnwrap(operation["range"] as? [String: Int])
            let start = try XCTUnwrap(range["startIndex"])
            let end = try XCTUnwrap(range["endIndex"])
            XCTAssertGreaterThanOrEqual(start, 1)
            XCTAssertGreaterThan(end, start)
            XCTAssertLessThanOrEqual(end, documentEnd)
        }
        XCTAssertTrue(JSONSerialization.isValidJSONObject([
            "requests": template.styleRequests,
        ]))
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
                marker: "Quill session: fallback"
            )
        )

        XCTAssertFalse(template.text.contains("# old-session"))
        XCTAssertFalse(template.text.contains("engine: parakeet"))
        XCTAssertTrue(template.text.contains("The readable fallback transcript."))
    }
}
