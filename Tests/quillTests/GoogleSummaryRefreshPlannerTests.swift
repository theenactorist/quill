import Foundation
import XCTest

@testable import quill

final class GoogleSummaryRefreshPlannerTests: XCTestCase {
    private let fallback = GoogleDocumentTemplate.unavailableSummaryText
    private let marker = "Quill export v2: s1:summary"

    func testDecodesTabTextRunsWithAbsoluteUTF16Indices() throws {
        let snapshot = try GoogleDocumentSnapshot.decodeAPIResponse(
            fixtureData()
        )

        XCTAssertEqual(snapshot.revisionID, "rev-9")
        XCTAssertEqual(snapshot.tabs.map(\.id), ["t.0", "t.transcript"])
        let summary = try XCTUnwrap(snapshot.tabs.first)
        XCTAssertEqual(
            summary.uniqueUTF16Range(of: fallback),
            17..<(17 + fallback.utf16.count)
        )
        XCTAssertTrue(summary.text.contains(marker))
    }

    func testPlansExactFallbackReplacementInSummaryTab() throws {
        let snapshot = try GoogleDocumentSnapshot.decodeAPIResponse(
            fixtureData()
        )
        let replacement = try XCTUnwrap(
            GoogleDocumentTemplate.makeSummaryReplacement(
                markdown: """
                # Summary

                The launch remains on track.

                ## Decisions

                - [1:05] Ship Friday.
                """
            )
        )
        let decision = GoogleSummaryRefreshPlanner.decide(
            snapshot: snapshot,
            summaryTabID: "t.0",
            expectedMarker: marker,
            fallbackText: fallback,
            replacement: replacement
        )
        guard case .update(let plan) = decision else {
            return XCTFail("expected a safe refresh plan")
        }

        XCTAssertEqual(plan.revisionID, "rev-9")
        XCTAssertEqual(plan.tabID, "t.0")
        XCTAssertEqual(
            plan.replacementRange,
            17..<(17 + fallback.utf16.count)
        )

        let requests = plan.requests
        let deletion = try operation(
            "deleteContentRange",
            in: requests[0]
        )
        let deletionRange = try XCTUnwrap(
            deletion["range"] as? [String: Any]
        )
        XCTAssertEqual(deletionRange["startIndex"] as? Int, 17)
        XCTAssertEqual(
            deletionRange["endIndex"] as? Int,
            17 + fallback.utf16.count
        )
        XCTAssertEqual(deletionRange["tabId"] as? String, "t.0")

        let insertion = try operation("insertText", in: requests[1])
        let location = try XCTUnwrap(
            insertion["location"] as? [String: Any]
        )
        XCTAssertEqual(location["index"] as? Int, 17)
        XCTAssertEqual(location["tabId"] as? String, "t.0")
        XCTAssertEqual(insertion["text"] as? String, replacement.text)

        for (sourceRequest, request) in zip(
            replacement.styleRequests,
            requests.dropFirst(2)
        ) {
            let sourceStyle = try XCTUnwrap(
                sourceRequest.values.first as? [String: Any]
            )
            let sourceRange = try XCTUnwrap(
                sourceStyle["range"] as? [String: Any]
            )
            let style = try XCTUnwrap(
                request.values.first as? [String: Any]
            )
            let range = try XCTUnwrap(
                style["range"] as? [String: Any]
            )
            XCTAssertEqual(range["tabId"] as? String, "t.0")
            XCTAssertEqual(
                range["startIndex"] as? Int,
                try XCTUnwrap(sourceRange["startIndex"] as? Int) + 16
            )
            XCTAssertEqual(
                range["endIndex"] as? Int,
                try XCTUnwrap(sourceRange["endIndex"] as? Int) + 16
            )
            XCTAssertLessThanOrEqual(
                try XCTUnwrap(range["endIndex"] as? Int),
                17 + replacement.text.utf16.count
            )
        }
        XCTAssertTrue(
            JSONSerialization.isValidJSONObject(["requests": requests])
        )
    }

    func testUnicodeBeforeFallbackUsesUTF16Range() throws {
        let prefix = "Notes 🪶 "
        let tab = GoogleDocumentTabSnapshot(
            id: "summary",
            title: "Summary",
            textRuns: [
                .init(
                    startIndex: 5,
                    endIndex: 5 + prefix.utf16.count + fallback.utf16.count,
                    content: "\(prefix)\(fallback)"
                ),
                .init(
                    startIndex: 200,
                    endIndex: 200 + marker.utf16.count,
                    content: marker
                ),
            ]
        )

        let expectedStart = 5 + prefix.utf16.count
        XCTAssertEqual(
            tab.uniqueUTF16Range(of: fallback),
            expectedStart..<(expectedStart + fallback.utf16.count)
        )
    }

    func testDecoderRejectsMismatchedServerUTF16Range() throws {
        let data = Data(
            """
            {
              "revisionId": "rev",
              "tabs": [
                {
                  "tabProperties": {
                    "tabId": "summary",
                    "title": "Summary",
                    "index": 0
                  },
                  "documentTab": {
                    "body": {
                      "content": [
                        {
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 10,
                                "endIndex": 500,
                                "textRun": {
                                  "content": "\(fallback)"
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              ]
            }
            """.utf8
        )

        let snapshot = try GoogleDocumentSnapshot.decodeAPIResponse(data)
        XCTAssertTrue(try XCTUnwrap(snapshot.tabs.first).textRuns.isEmpty)
    }

    func testSkipsUnmanagedEditedAndAmbiguousTabs() throws {
        let replacement = try XCTUnwrap(
            GoogleDocumentTemplate.makeSummaryReplacement(
                markdown: "# Summary\n\nA grounded result."
            )
        )
        let unmanaged = GoogleDocumentSnapshot(
            revisionID: "rev",
            tabs: [
                .init(
                    id: "summary",
                    title: "Summary",
                    textRuns: [
                        .init(
                            startIndex: 1,
                            endIndex: 1 + fallback.utf16.count,
                            content: fallback
                        ),
                    ]
                ),
            ]
        )
        if case .skipUnmanaged = GoogleSummaryRefreshPlanner.decide(
            snapshot: unmanaged,
            summaryTabID: "summary",
            expectedMarker: marker,
            fallbackText: fallback,
            replacement: replacement
        ) {
            // Expected.
        } else {
            XCTFail("a tab without Quill's marker must not be changed")
        }

        let edited = snapshot(
            runs: [
                .init(
                    startIndex: 1,
                    endIndex: 30,
                    content: "Summary unavailable — see notes."
                ),
            ]
        )
        if case .skipModified = GoogleSummaryRefreshPlanner.decide(
            snapshot: edited,
            summaryTabID: "summary",
            expectedMarker: marker,
            fallbackText: fallback,
            replacement: replacement
        ) {
            // Expected.
        } else {
            XCTFail("an edited fallback must be preserved")
        }

        let ambiguous = snapshot(
            runs: [
                .init(
                    startIndex: 1,
                    endIndex: 1 + fallback.utf16.count,
                    content: fallback
                ),
                .init(
                    startIndex: 100,
                    endIndex: 100 + fallback.utf16.count,
                    content: fallback
                ),
            ]
        )
        if case .skipModified = GoogleSummaryRefreshPlanner.decide(
            snapshot: ambiguous,
            summaryTabID: "summary",
            expectedMarker: marker,
            fallbackText: fallback,
            replacement: replacement
        ) {
            // Expected.
        } else {
            XCTFail("an ambiguous fallback must be preserved")
        }

        let fallbackAndReplacement = snapshot(
            runs: [
                .init(
                    startIndex: 1,
                    endIndex: 1 + fallback.utf16.count,
                    content: fallback
                ),
                .init(
                    startIndex: 100,
                    endIndex: 100 + replacement.text.utf16.count,
                    content: replacement.text
                ),
            ]
        )
        if case .skipModified = GoogleSummaryRefreshPlanner.decide(
            snapshot: fallbackAndReplacement,
            summaryTabID: "summary",
            expectedMarker: marker,
            fallbackText: fallback,
            replacement: replacement
        ) {
            // Expected.
        } else {
            XCTFail("fallback plus replacement must not be marked complete")
        }
    }

    func testMissingRevisionLeavesFallbackRetryable() throws {
        let replacement = try XCTUnwrap(
            GoogleDocumentTemplate.makeSummaryReplacement(
                markdown: "# Summary\n\nA grounded result."
            )
        )
        let withoutRevision = GoogleDocumentSnapshot(
            revisionID: nil,
            tabs: snapshot(
                runs: [
                    .init(
                        startIndex: 1,
                        endIndex: 1 + fallback.utf16.count,
                        content: fallback
                    ),
                ]
            ).tabs
        )

        if case .retryableInvalidState =
            GoogleSummaryRefreshPlanner.decide(
                snapshot: withoutRevision,
                summaryTabID: "summary",
                expectedMarker: marker,
                fallbackText: fallback,
                replacement: replacement
            )
        {
            // Expected.
        } else {
            XCTFail("missing revision must remain retryable")
        }
    }

    func testResponseLossRetryRecognizesAlreadyInsertedSummary() throws {
        let replacement = try XCTUnwrap(
            GoogleDocumentTemplate.makeSummaryReplacement(
                markdown: "# Summary\n\nA grounded result."
            )
        )
        let current = snapshot(
            runs: [
                .init(
                    startIndex: 1,
                    endIndex: 1 + replacement.text.utf16.count,
                    content: replacement.text
                ),
            ]
        )

        if case .alreadyCurrent = GoogleSummaryRefreshPlanner.decide(
            snapshot: current,
            summaryTabID: "summary",
            expectedMarker: marker,
            fallbackText: fallback,
            replacement: replacement
        ) {
            // Expected.
        } else {
            XCTFail("a completed response-loss retry must not append again")
        }
    }

    func testV2FallbackReceiptBecomesRefreshableOnlyAfterLocalSummary()
        throws
    {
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
              "version": 2,
              "status": "exported",
              "document_id": "doc",
              "document_url": "https://docs.google.com/document/d/doc/edit",
              "summary_tab_id": "t.0",
              "transcript_tab_id": "t.1"
            }
            """.utf8
        ).write(to: session.appendingPathComponent("google-doc.json"))
        XCTAssertFalse(
            GoogleExportCoordinator.needsExportOrSummaryRefresh(
                session: session
            )
        )

        try Data("# Summary\n\nRecovered.".utf8).write(
            to: session.appendingPathComponent("summary.md")
        )
        XCTAssertFalse(
            GoogleExportCoordinator.needsExportOrSummaryRefresh(
                session: session
            )
        )

        let committed = MeetingSummary(
            engine: "apple-foundation-models",
            model: "system-language-model",
            createdAt: "2026-07-30T20:00:00Z",
            overview: "Recovered.",
            keyPoints: [],
            decisions: [],
            actionItems: [],
            openQuestions: []
        )
        try JSONEncoder().encode(committed).write(
            to: session.appendingPathComponent("summary.json")
        )
        XCTAssertTrue(
            GoogleExportCoordinator.needsExportOrSummaryRefresh(
                session: session
            )
        )

        try Data(
            """
            {
              "version": 3,
              "status": "exported",
              "document_id": "doc",
              "document_url": "https://docs.google.com/document/d/doc/edit",
              "summary_tab_id": "t.0",
              "transcript_tab_id": "t.1",
              "summary_export_status": "complete"
            }
            """.utf8
        ).write(
            to: session.appendingPathComponent("google-doc.json"),
            options: .atomic
        )
        XCTAssertFalse(
            GoogleExportCoordinator.needsExportOrSummaryRefresh(
                session: session
            )
        )
    }

    private func snapshot(
        runs: [GoogleDocumentTextRun]
    ) -> GoogleDocumentSnapshot {
        GoogleDocumentSnapshot(
            revisionID: "rev",
            tabs: [
                .init(
                    id: "summary",
                    title: "Summary",
                    textRuns:
                        runs
                        + [
                            .init(
                                startIndex: 500,
                                endIndex: 500 + marker.utf16.count,
                                content: marker
                            ),
                        ]
                ),
                .init(
                    id: "transcript",
                    title: "Transcript",
                    textRuns: []
                ),
            ]
        )
    }

    private func fixtureData() -> Data {
        Data(
            """
            {
              "revisionId": "rev-9",
              "tabs": [
                {
                  "tabProperties": {
                    "tabId": "t.0",
                    "title": "Summary",
                    "index": 0
                  },
                  "documentTab": {
                    "body": {
                      "content": [
                        {
                          "startIndex": 0,
                          "endIndex": 1,
                          "sectionBreak": {}
                        },
                        {
                          "startIndex": 1,
                          "endIndex": 9,
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 1,
                                "endIndex": 9,
                                "textRun": { "content": "Meeting\\n" }
                              }
                            ]
                          }
                        },
                        {
                          "startIndex": 9,
                          "endIndex": 17,
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 9,
                                "endIndex": 17,
                                "textRun": { "content": "Summary\\n" }
                              }
                            ]
                          }
                        },
                        {
                          "startIndex": 17,
                          "endIndex": 62,
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 17,
                                "endIndex": 62,
                                "textRun": {
                                  "content": "\(fallback)\\n"
                                }
                              }
                            ]
                          }
                        },
                        {
                          "startIndex": 62,
                          "endIndex": 81,
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 62,
                                "endIndex": 81,
                                "textRun": {
                                  "content": "Generated by Quill\\n"
                                }
                              }
                            ]
                          }
                        },
                        {
                          "startIndex": 81,
                          "endIndex": 109,
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 81,
                                "endIndex": 109,
                                "textRun": {
                                  "content": "\(marker)\\n"
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                },
                {
                  "tabProperties": {
                    "tabId": "t.transcript",
                    "title": "Transcript",
                    "index": 1
                  },
                  "documentTab": {
                    "body": {
                      "content": [
                        {
                          "startIndex": 1,
                          "endIndex": 32,
                          "paragraph": {
                            "elements": [
                              {
                                "startIndex": 1,
                                "endIndex": 32,
                                "textRun": {
                                  "content": "Quill export v2: s1:transcript\\n"
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              ]
            }
            """.utf8
        )
    }

    private func operation(
        _ name: String,
        in request: [String: Any]
    ) throws -> [String: Any] {
        try XCTUnwrap(request[name] as? [String: Any])
    }
}
