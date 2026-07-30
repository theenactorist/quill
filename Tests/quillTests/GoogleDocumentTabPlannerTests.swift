import Foundation
import XCTest

@testable import quill

final class GoogleDocumentTabPlannerTests: XCTestCase {
    func testBlankDocumentRenamesInitialTabAndAddsTranscript() throws {
        let requests = GoogleDocumentTabPlanner.setupRequests(
            tabs: [
                .init(id: "initial", title: "Tab 1", index: 0),
            ]
        )

        XCTAssertEqual(requests.count, 2)
        let rename = try operation(
            "updateDocumentTabProperties",
            in: requests[0]
        )
        let properties = try XCTUnwrap(
            rename["tabProperties"] as? [String: Any]
        )
        XCTAssertEqual(properties["tabId"] as? String, "initial")
        XCTAssertEqual(properties["title"] as? String, "Summary")
        XCTAssertEqual(rename["fields"] as? String, "title")

        let add = try operation("addDocumentTab", in: requests[1])
        let addedProperties = try XCTUnwrap(
            add["tabProperties"] as? [String: Any]
        )
        XCTAssertEqual(addedProperties["title"] as? String, "Transcript")
        XCTAssertEqual(addedProperties["index"] as? Int, 1)
        XCTAssertTrue(
            JSONSerialization.isValidJSONObject(["requests": requests])
        )
    }

    func testDecodesGoogleTabStructureResponse() throws {
        let data = Data(
            """
            {
              "revisionId": "revision-7",
              "tabs": [
                {
                  "tabProperties": {
                    "tabId": "summary-id",
                    "title": "Summary",
                    "index": 0
                  }
                },
                {
                  "tabProperties": {
                    "tabId": "transcript-id",
                    "title": "Transcript",
                    "index": 1
                  }
                }
              ]
            }
            """.utf8
        )

        XCTAssertEqual(
            try GoogleDocumentStructure.decodeAPIResponse(data),
            GoogleDocumentStructure(
                revisionID: "revision-7",
                tabs: [
                    .init(
                        id: "summary-id",
                        title: "Summary",
                        index: 0
                    ),
                    .init(
                        id: "transcript-id",
                        title: "Transcript",
                        index: 1
                    ),
                ]
            )
        )
    }

    func testSummaryOnlyDocumentAddsOnlyTranscript() throws {
        let requests = GoogleDocumentTabPlanner.setupRequests(
            tabs: [
                .init(id: "summary", title: "Summary", index: 0),
            ]
        )

        XCTAssertEqual(requests.count, 1)
        _ = try operation("addDocumentTab", in: requests[0])
    }

    func testProvisionedDocumentNeedsNoStructuralWrites() {
        let tabs = [
            GoogleDocumentTabDescriptor(
                id: "summary",
                title: "Summary",
                index: 0
            ),
            GoogleDocumentTabDescriptor(
                id: "transcript",
                title: "Transcript",
                index: 1
            ),
        ]

        XCTAssertTrue(
            GoogleDocumentTabPlanner.setupRequests(tabs: tabs).isEmpty
        )
        XCTAssertEqual(
            GoogleDocumentTabPlanner.resolve(tabs: tabs),
            GoogleDocumentTabIDs(
                summary: "summary",
                transcript: "transcript"
            )
        )
    }

    func testStoredTabIDsSurviveUserRenamingTabs() {
        let tabs = [
            GoogleDocumentTabDescriptor(
                id: "summary-id",
                title: "Executive notes",
                index: 0
            ),
            GoogleDocumentTabDescriptor(
                id: "transcript-id",
                title: "Verbatim",
                index: 1
            ),
        ]

        XCTAssertEqual(
            GoogleDocumentTabPlanner.resolve(
                tabs: tabs,
                preferredSummaryTabID: "summary-id",
                preferredTranscriptTabID: "transcript-id"
            ),
            GoogleDocumentTabIDs(
                summary: "summary-id",
                transcript: "transcript-id"
            )
        )
        XCTAssertTrue(
            GoogleDocumentTabPlanner.setupRequests(
                tabs: tabs,
                preferredSummaryTabID: "summary-id",
                preferredTranscriptTabID: "transcript-id"
            ).isEmpty
        )
    }

    func testTranscriptOnlyDocumentAddsSummaryWithoutDuplicatingTranscript()
        throws
    {
        let requests = GoogleDocumentTabPlanner.setupRequests(
            tabs: [
                .init(id: "transcript", title: "Transcript", index: 0),
            ]
        )

        XCTAssertEqual(requests.count, 1)
        let add = try operation("addDocumentTab", in: requests[0])
        let properties = try XCTUnwrap(
            add["tabProperties"] as? [String: Any]
        )
        XCTAssertEqual(properties["title"] as? String, "Summary")
        XCTAssertEqual(properties["index"] as? Int, 0)
    }

    func testContentRecoveryWritesOnlyTabsWhoseMarkersAreMissing() throws {
        let template = makeTemplate()
        let tabIDs = GoogleDocumentTabIDs(
            summary: "summary-id",
            transcript: "transcript-id"
        )

        let fresh = GoogleDocumentContentPlanner.requests(
            template: template,
            tabIDs: tabIDs,
            existingDocumentData: Data()
        )
        XCTAssertEqual(
            try targetedTabIDs(in: fresh),
            Set(["summary-id", "transcript-id"])
        )

        let summaryComplete = GoogleDocumentContentPlanner.requests(
            template: template,
            tabIDs: tabIDs,
            existingDocumentData: Data(template.summaryTab.marker.utf8)
        )
        XCTAssertEqual(
            try targetedTabIDs(in: summaryComplete),
            Set(["transcript-id"])
        )

        let bothComplete = GoogleDocumentContentPlanner.requests(
            template: template,
            tabIDs: tabIDs,
            existingDocumentData: Data(
                "\(template.summaryTab.marker) \(template.transcriptTab.marker)"
                    .utf8
            )
        )
        XCTAssertTrue(bothComplete.isEmpty)
    }

    private func makeTemplate() -> GoogleDocumentTemplate {
        GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: "Recovery",
                startedAt: Date(timeIntervalSince1970: 2_000_000_000),
                location: nil,
                meetingContext: nil,
                summary: "A reliable summary.",
                transcriptSegments: [
                    .init(
                        speaker: "me",
                        start_ms: 0,
                        end_ms: 1_000,
                        text: "Transcript."
                    ),
                ],
                fallbackTranscript: "unused",
                marker: "Quill export v2: recovery"
            )
        )
    }

    private func targetedTabIDs(
        in requests: [[String: Any]]
    ) throws -> Set<String> {
        var result = Set<String>()
        for request in requests {
            let operation = try XCTUnwrap(
                request.values.first as? [String: Any]
            )
            if let location = operation["location"] as? [String: Any],
                let tabID = location["tabId"] as? String
            {
                result.insert(tabID)
            } else if let range = operation["range"] as? [String: Any],
                let tabID = range["tabId"] as? String
            {
                result.insert(tabID)
            }
        }
        return result
    }

    private func operation(
        _ name: String,
        in request: [String: Any]
    ) throws -> [String: Any] {
        try XCTUnwrap(request[name] as? [String: Any])
    }
}
