import Foundation
import XCTest

@testable import quill

final class DashboardSessionScannerTests: XCTestCase {
    func testBuildsRecentMeetingRowFromLocalReceipts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let session = root.appendingPathComponent(
            "2026.07.29-1100",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        try writeJSON(
            [
                "started": "2026-07-29T15:00:00Z",
                "ended": "2026-07-29T16:00:00Z",
                "duration_seconds": 3_600,
            ],
            to: session.appendingPathComponent("meta.json")
        )
        try writeJSON(
            [
                "overview": "The team approved the launch plan.",
            ],
            to: session.appendingPathComponent("summary.json")
        )
        try writeJSON(
            [
                "status": "exported",
                "event_summary": "Launch review",
                "document_url":
                    "https://docs.google.com/document/d/test-document/edit",
            ],
            to: session.appendingPathComponent("google-doc.json")
        )
        try Data("transcript".utf8).write(
            to: session.appendingPathComponent("transcript.md")
        )
        try Data("summary".utf8).write(
            to: session.appendingPathComponent("summary.md")
        )
        try Data([0, 1, 2]).write(
            to: session.appendingPathComponent("mic.caf")
        )

        let now = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-07-31T16:00:00Z")
        )
        let meetings = DashboardSessionScanner.load(
            root: root,
            retentionDays: 7,
            now: now
        )

        XCTAssertEqual(meetings.count, 1)
        XCTAssertEqual(meetings[0].title, "Launch review")
        XCTAssertEqual(meetings[0].durationText, "1h 0m")
        XCTAssertEqual(meetings[0].stageText, "Google Doc ready")
        XCTAssertEqual(
            meetings[0].overview,
            "The team approved the launch plan."
        )
        XCTAssertEqual(meetings[0].audioStatus, "Audio deletes in 5 days")
        XCTAssertNotNil(meetings[0].transcriptURL)
        XCTAssertNotNil(meetings[0].summaryURL)
        XCTAssertNotNil(meetings[0].googleDocumentURL)
    }

    func testShowsCompletedLocalAudioDeletion() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let session = root.appendingPathComponent(
            "2026.07.28-0900",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: session,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        try writeJSON(
            [
                "started": "2026-07-28T13:00:00Z",
                "ended": "2026-07-28T13:30:00Z",
                "duration_seconds": 1_800,
            ],
            to: session.appendingPathComponent("meta.json")
        )
        try writeJSON(
            ["deleted_files": ["mic.caf", "system.caf"]],
            to: session.appendingPathComponent("retention.json")
        )

        let meeting = try XCTUnwrap(
            DashboardSessionScanner.load(
                root: root,
                retentionDays: 7
            ).first
        )
        XCTAssertEqual(meeting.audioStatus, "Local audio deleted")
        XCTAssertEqual(meeting.stageText, "Recorded")
    }

    func testMeetingHistoryIsNotCappedAtTwelveSessions() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        for day in 1...15 {
            let dayText = String(format: "%02d", day)
            let session = root.appendingPathComponent(
                "2026.07.\(dayText)-0900",
                isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: session,
                withIntermediateDirectories: true
            )
            try writeJSON(
                [
                    "started": "2026-07-\(dayText)T13:00:00Z",
                    "ended": "2026-07-\(dayText)T13:30:00Z",
                    "duration_seconds": 1_800,
                ],
                to: session.appendingPathComponent("meta.json")
            )
        }

        XCTAssertEqual(
            DashboardSessionScanner.load(
                root: root,
                retentionDays: 7
            ).count,
            15
        )
    }

    private func writeJSON(_ value: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url)
    }
}
