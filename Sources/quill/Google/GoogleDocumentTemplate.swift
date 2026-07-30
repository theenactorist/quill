import Foundation

struct GoogleTranscriptSegment: Codable, Equatable, Sendable {
    let speaker: String
    let start_ms: Int
    let end_ms: Int
    let text: String
}

struct GoogleDocumentInput {
    let title: String
    let startedAt: Date
    let location: String?
    let meetingContext: String?
    let summary: String?
    let transcriptSegments: [GoogleTranscriptSegment]
    let fallbackTranscript: String
    let marker: String
}

/// One tab's text plus the style operations that turn it into a readable
/// meeting artifact. Positions use UTF-16 code units because Google Docs
/// indices follow that convention rather than Swift grapheme counts.
struct GoogleDocumentTabTemplate {
    let text: String
    let styleRequests: [[String: Any]]
    let marker: String

    /// Attach every request to one specific Google Docs tab. Without `tabId`,
    /// the API silently targets the first tab in a multi-tab document.
    func requests(
        tabID: String,
        insertionIndex: Int = 1
    ) -> [[String: Any]] {
        var targeted: [[String: Any]] = [
            [
                "insertText": [
                    "location": [
                        "index": insertionIndex,
                        "tabId": tabID,
                    ],
                    "text": text,
                ],
            ],
        ]
        targeted += styleRequests.compactMap { request in
            guard
                let name = request.keys.first,
                var operation = request[name] as? [String: Any],
                var range = operation["range"] as? [String: Any]
            else { return nil }
            let offset = insertionIndex - 1
            if let start = range["startIndex"] as? Int {
                range["startIndex"] = start + offset
            }
            if let end = range["endIndex"] as? Int {
                range["endIndex"] = end + offset
            }
            range["tabId"] = tabID
            operation["range"] = range
            return [name: operation]
        }
        return targeted
    }
}

/// Two independently formatted tabs in one Google Doc. The first tab is the
/// concise Apple summary; the second is the complete speaker transcript.
struct GoogleDocumentTemplate {
    static let unavailableSummaryText =
        "No reliable on-device summary was available."

    let summaryTab: GoogleDocumentTabTemplate
    let transcriptTab: GoogleDocumentTabTemplate

    static func make(input: GoogleDocumentInput) -> GoogleDocumentTemplate {
        let date = DateFormatter.localizedString(
            from: input.startedAt,
            dateStyle: .long,
            timeStyle: .short
        )
        var metadata = date
        if let location = cleaned(input.location) {
            metadata += "  •  \(location)"
        }

        var summary = Builder()
        appendHeader(
            to: &summary,
            title: input.title,
            metadata: metadata
        )
        if let context = cleaned(input.meetingContext) {
            summary.appendSection(
                title: "Meeting context",
                body: context
            )
        }
        if let summaryText = cleaned(input.summary) {
            summary.appendMarkdownSection(
                title: "Summary",
                markdown: summaryText
            )
        } else {
            summary.appendSection(
                title: "Summary",
                body: unavailableSummaryText
            )
        }
        let summaryMarker = "\(input.marker):summary"
        appendFooter(to: &summary, marker: summaryMarker)

        var transcript = Builder()
        appendHeader(
            to: &transcript,
            title: input.title,
            metadata: metadata
        )
        let transcriptHeading = transcript.append("Transcript\n")
        transcript.addParagraphStyle(
            range: transcriptHeading,
            namedStyle: "HEADING_1",
            spaceBelow: 6
        )
        if input.transcriptSegments.isEmpty {
            _ = transcript.append(
                "\(cleanFallback(input.fallbackTranscript))\n\n"
            )
        } else {
            for segment in input.transcriptSegments {
                let timestampRange = transcript.append(
                    "\(clock(segment.start_ms))  "
                )
                transcript.addTextStyle(
                    range: timestampRange,
                    properties: [
                        "foregroundColor": color(
                            red: 0.45,
                            green: 0.48,
                            blue: 0.53
                        ),
                        "fontSize": points(9),
                    ],
                    fields: "foregroundColor,fontSize"
                )

                let speakerRange = transcript.append(
                    "\(speakerLabel(segment.speaker))\n"
                )
                transcript.addTextStyle(
                    range: speakerRange,
                    properties: [
                        "bold": true,
                        "foregroundColor": color(
                            red: 0.16,
                            green: 0.20,
                            blue: 0.27
                        ),
                    ],
                    fields: "bold,foregroundColor"
                )
                _ = transcript.append("\(segment.text)\n\n")
            }
        }
        let transcriptMarker = "\(input.marker):transcript"
        appendFooter(to: &transcript, marker: transcriptMarker)

        return GoogleDocumentTemplate(
            summaryTab: GoogleDocumentTabTemplate(
                text: summary.text,
                styleRequests: summary.requests,
                marker: summaryMarker
            ),
            transcriptTab: GoogleDocumentTabTemplate(
                text: transcript.text,
                styleRequests: transcript.requests,
                marker: transcriptMarker
            )
        )
    }

    /// Format only the generated summary body. This is used to replace the
    /// exact fallback sentence in an already-exported tab while preserving its
    /// meeting header, Calendar context, footer, and any user-added content.
    static func makeSummaryReplacement(
        markdown: String
    ) -> GoogleDocumentTabTemplate? {
        guard let markdown = cleaned(markdown) else { return nil }
        var builder = Builder()
        builder.appendMarkdownBody(
            markdown,
            excludingTitle: "Summary"
        )
        return GoogleDocumentTabTemplate(
            text: builder.text,
            styleRequests: builder.requests,
            marker: ""
        )
    }

    private static func appendHeader(
        to builder: inout Builder,
        title: String,
        metadata: String
    ) {
        let titleRange = builder.append("\(title)\n")
        builder.addParagraphStyle(
            range: titleRange,
            namedStyle: "TITLE",
            spaceBelow: 8
        )
        let metadataRange = builder.append("\(metadata)\n\n")
        builder.addTextStyle(
            range: metadataRange,
            properties: [
                "foregroundColor": color(red: 0.38, green: 0.41, blue: 0.46),
                "fontSize": points(10),
            ],
            fields: "foregroundColor,fontSize"
        )
    }

    private static func appendFooter(
        to builder: inout Builder,
        marker: String
    ) {
        let footerRange = builder.append(
            "Generated by Quill • audio processed locally\n\(marker)\n"
        )
        builder.addTextStyle(
            range: footerRange,
            properties: [
                "italic": true,
                "foregroundColor": color(red: 0.52, green: 0.55, blue: 0.60),
                "fontSize": points(8),
            ],
            fields: "italic,foregroundColor,fontSize"
        )
    }

    private static func cleaned(_ value: String?) -> String? {
        guard
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else { return nil }
        return value
    }

    private static func cleanFallback(_ value: String) -> String {
        let lines = value.components(separatedBy: .newlines)
        let cleaned = lines.drop {
            let line = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return line.isEmpty || line.hasPrefix("# ") || line.hasPrefix("engine:")
        }
        return cleaned.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func speakerLabel(_ value: String) -> String {
        switch value.lowercased() {
        case "me": return "You"
        case "them": return "Others"
        default:
            return value.prefix(1).uppercased() + String(value.dropFirst())
        }
    }

    private static func clock(_ milliseconds: Int) -> String {
        let total = milliseconds / 1000
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }

    private static func points(_ value: Double) -> [String: Any] {
        ["magnitude": value, "unit": "PT"]
    }

    private static func color(
        red: Double,
        green: Double,
        blue: Double
    ) -> [String: Any] {
        [
            "color": [
                "rgbColor": [
                    "red": red,
                    "green": green,
                    "blue": blue,
                ],
            ],
        ]
    }

    private struct Builder {
        var text = ""
        var requests: [[String: Any]] = []

        private var nextIndex: Int {
            1 + text.utf16.count
        }

        mutating func append(_ value: String) -> Range<Int> {
            let start = nextIndex
            text += value
            return start..<nextIndex
        }

        mutating func appendSection(title: String, body: String) {
            let heading = append("\(title)\n")
            addParagraphStyle(
                range: heading,
                namedStyle: "HEADING_1",
                spaceBelow: 4
            )
            _ = append("\(body)\n\n")
        }

        mutating func appendMarkdownSection(
            title: String,
            markdown: String
        ) {
            let heading = append("\(title)\n")
            addParagraphStyle(
                range: heading,
                namedStyle: "HEADING_1",
                spaceBelow: 4
            )
            appendMarkdownBody(
                markdown,
                excludingTitle: title
            )
        }

        mutating func appendMarkdownBody(
            _ markdown: String,
            excludingTitle title: String
        ) {
            for rawLine in markdown.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if line.lowercased().hasPrefix("engine:") {
                    continue
                }
                if line.hasPrefix("#") {
                    let subheading = line
                        .drop { $0 == "#" }
                        .trimmingCharacters(in: .whitespaces)
                    if subheading.isEmpty || subheading == title {
                        continue
                    }
                    let range = append("\(subheading)\n")
                    addParagraphStyle(
                        range: range,
                        namedStyle: "HEADING_2",
                        spaceBelow: 2
                    )
                } else if line.hasPrefix("- ") {
                    _ = append("• \(line.dropFirst(2))\n")
                } else {
                    _ = append(line.isEmpty ? "\n" : "\(line)\n")
                }
            }
            _ = append("\n")
        }

        mutating func addParagraphStyle(
            range: Range<Int>,
            namedStyle: String,
            spaceBelow: Double
        ) {
            requests.append([
                "updateParagraphStyle": [
                    "range": apiRange(range),
                    "paragraphStyle": [
                        "namedStyleType": namedStyle,
                        "spaceBelow": GoogleDocumentTemplate.points(spaceBelow),
                    ],
                    "fields": "namedStyleType,spaceBelow",
                ],
            ])
        }

        mutating func addTextStyle(
            range: Range<Int>,
            properties: [String: Any],
            fields: String
        ) {
            requests.append([
                "updateTextStyle": [
                    "range": apiRange(range),
                    "textStyle": properties,
                    "fields": fields,
                ],
            ])
        }

        private func apiRange(_ range: Range<Int>) -> [String: Any] {
            [
                "startIndex": range.lowerBound,
                "endIndex": range.upperBound,
            ]
        }
    }
}
