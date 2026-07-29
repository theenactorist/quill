import Foundation
import XCTest

@testable import quill

final class GoogleCalendarMatcherTests: XCTestCase {
    func testChoosesEventWithGreatestRecordingOverlap() {
        let recordingStart = date("2033-05-18T14:00:00Z")
        let recordingEnd = date("2033-05-18T15:00:00Z")
        let short = event(
            id: "short",
            start: "2033-05-18T14:05:00Z",
            end: "2033-05-18T14:20:00Z"
        )
        let long = event(
            id: "long",
            start: "2033-05-18T14:10:00Z",
            end: "2033-05-18T14:55:00Z"
        )

        let match = GoogleCalendarMatcher.bestMatch(
            events: [short, long],
            recordingStart: recordingStart,
            recordingEnd: recordingEnd
        )

        XCTAssertEqual(match?.id, "long")
    }

    func testIgnoresCancelledAllDayAndNonOverlappingEvents() {
        let recordingStart = date("2033-05-18T14:00:00Z")
        let recordingEnd = date("2033-05-18T15:00:00Z")
        let cancelled = event(
            id: "cancelled",
            status: "cancelled",
            start: "2033-05-18T14:00:00Z",
            end: "2033-05-18T15:00:00Z"
        )
        let allDay = GoogleCalendarEvent(
            id: "all-day",
            status: "confirmed",
            summary: "All day",
            description: nil,
            location: nil,
            htmlLink: nil,
            start: .init(dateTime: nil, date: "2033-05-18"),
            end: .init(dateTime: nil, date: "2033-05-19")
        )
        let later = event(
            id: "later",
            start: "2033-05-18T15:30:00Z",
            end: "2033-05-18T16:00:00Z"
        )

        let match = GoogleCalendarMatcher.bestMatch(
            events: [cancelled, allDay, later],
            recordingStart: recordingStart,
            recordingEnd: recordingEnd
        )

        XCTAssertNil(match)
    }

    func testTieUsesClosestEventStart() {
        let recordingStart = date("2033-05-18T14:00:00Z")
        let recordingEnd = date("2033-05-18T15:00:00Z")
        let farther = event(
            id: "farther",
            start: "2033-05-18T13:30:00Z",
            end: "2033-05-18T14:30:00Z"
        )
        let closer = event(
            id: "closer",
            start: "2033-05-18T14:00:00Z",
            end: "2033-05-18T14:30:00Z"
        )

        let match = GoogleCalendarMatcher.bestMatch(
            events: [farther, closer],
            recordingStart: recordingStart,
            recordingEnd: recordingEnd
        )

        XCTAssertEqual(match?.id, "closer")
    }

    private func event(
        id: String,
        status: String = "confirmed",
        start: String,
        end: String
    ) -> GoogleCalendarEvent {
        GoogleCalendarEvent(
            id: id,
            status: status,
            summary: id,
            description: nil,
            location: nil,
            htmlLink: nil,
            start: .init(dateTime: start, date: nil),
            end: .init(dateTime: end, date: nil)
        )
    }

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }
}
