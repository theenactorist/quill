import Foundation

struct GoogleExportResult: Sendable {
    let documentID: String
    let documentURL: URL
    let eventSummary: String?
}

enum GoogleExportError: Error, CustomStringConvertible {
    case invalidSessionMetadata(URL)
    case missingTranscript(URL)
    case invalidCalendarURL
    case invalidDocumentURL

    var description: String {
        switch self {
        case .invalidSessionMetadata(let url):
            return "can't read session timestamps from \(url.path)"
        case .missingTranscript(let url):
            return "transcript is missing at \(url.path)"
        case .invalidCalendarURL:
            return "couldn't construct Google Calendar request"
        case .invalidDocumentURL:
            return "Google returned an invalid document identifier"
        }
    }
}

actor GoogleExportCoordinator {
    nonisolated let settings: GoogleIntegrationSettings
    private let oauth: GoogleOAuthManager

    init(
        settings: GoogleIntegrationSettings,
        urlSession: URLSession = .shared
    ) {
        self.settings = settings
        oauth = GoogleOAuthManager(settings: settings, urlSession: urlSession)
    }

    func isAuthorized() async throws -> Bool {
        try await oauth.isAuthorized()
    }

    func authorizeInteractively() async throws {
        try await oauth.authorizeInteractively()
    }

    func logout() async throws {
        try await oauth.logout()
    }

    func exportIfEnabled(session: URL) async throws -> GoogleExportResult? {
        guard settings.enabled else { return nil }
        return try await export(session: session)
    }

    nonisolated static func hasSuccessfulReceipt(session: URL) -> Bool {
        GoogleDocReceipt.read(from: session)?.status == "exported"
    }

    func export(session: URL) async throws -> GoogleExportResult {
        let context = try SessionExportContext.read(from: session)
        let existing = GoogleDocReceipt.read(from: session)
        if let existing, existing.status == "exported",
            let result = existing.result
        {
            return result
        }

        let event = try await matchingCalendarEvent(
            startedAt: context.startedAt,
            endedAt: context.endedAt
        )
        let documentTitle = Self.documentTitle(context: context, event: event)
        let marker = "Quill export v2: \(context.sessionID)"
        let template = GoogleDocumentTemplate.make(
            input: GoogleDocumentInput(
                title: documentTitle,
                startedAt: context.startedAt,
                location: event?.location,
                meetingContext:
                    settings.includeEventDescription ? event?.description : nil,
                summary: context.summary,
                transcriptSegments: context.transcriptSegments,
                fallbackTranscript: context.transcript,
                marker: marker
            )
        )

        let documentID: String
        let documentURL: URL
        if let existing, existing.status != "exported",
            !existing.documentID.isEmpty,
            let url = URL(string: existing.documentURL)
        {
            documentID = existing.documentID
            documentURL = url
        } else {
            documentID = try await createDocument(title: documentTitle)
            guard let url = URL(
                string: "https://docs.google.com/document/d/\(documentID)/edit"
            ) else {
                throw GoogleExportError.invalidDocumentURL
            }
            documentURL = url
            try GoogleDocReceipt.created(
                documentID: documentID,
                documentURL: documentURL,
                event: event
            ).write(to: session)
        }

        // A version-1 export may have completed remotely before Quill wrote
        // its final receipt. Preserve that single-tab document instead of
        // duplicating its content into a new tab layout.
        let legacyMarker = "Quill session: \(context.sessionID)"
        if existing?.version == 1,
            try await documentContains(
                documentID: documentID,
                marker: legacyMarker
            )
        {
            let receipt = GoogleDocReceipt.exportedLegacy(
                documentID: documentID,
                documentURL: documentURL,
                event: event
            )
            try receipt.write(to: session)
            return GoogleExportResult(
                documentID: documentID,
                documentURL: documentURL,
                eventSummary: event?.summary
            )
        }

        let tabIDs = try await ensureDocumentTabs(
            documentID: documentID,
            preferredSummaryTabID: existing?.summaryTabID,
            preferredTranscriptTabID: existing?.transcriptTabID
        )
        try GoogleDocReceipt.tabsReady(
            documentID: documentID,
            documentURL: documentURL,
            event: event,
            tabIDs: tabIDs
        ).write(to: session)

        let documentData = try await readDocumentWithTabs(
            documentID: documentID
        )
        let contentRequests = GoogleDocumentContentPlanner.requests(
            template: template,
            tabIDs: tabIDs,
            existingDocumentData: documentData
        )
        if !contentRequests.isEmpty {
            try await applyDocumentUpdates(
                documentID: documentID,
                requests: contentRequests
            )
        }

        let receipt = GoogleDocReceipt.exported(
            documentID: documentID,
            documentURL: documentURL,
            event: event,
            tabIDs: tabIDs
        )
        try receipt.write(to: session)
        return GoogleExportResult(
            documentID: documentID,
            documentURL: documentURL,
            eventSummary: event?.summary
        )
    }

    private func matchingCalendarEvent(
        startedAt: Date,
        endedAt: Date
    ) async throws -> GoogleCalendarEvent? {
        let buffer: TimeInterval = 2 * 60 * 60
        let events = try await listEvents(
            from: startedAt.addingTimeInterval(-buffer),
            to: endedAt.addingTimeInterval(buffer)
        )
        return GoogleCalendarMatcher.bestMatch(
            events: events,
            recordingStart: startedAt,
            recordingEnd: endedAt
        )
    }

    private func listEvents(from start: Date, to end: Date) async throws
        -> [GoogleCalendarEvent]
    {
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-._~")
        )
        guard
            let calendarID = settings.calendarID.addingPercentEncoding(
                withAllowedCharacters: allowed
            ),
            var components = URLComponents(
                string: "https://www.googleapis.com"
            )
        else {
            throw GoogleExportError.invalidCalendarURL
        }
        components.percentEncodedPath =
            "/calendar/v3/calendars/\(calendarID)/events"
        let iso = ISO8601DateFormatter()
        components.queryItems = [
            URLQueryItem(name: "timeMin", value: iso.string(from: start)),
            URLQueryItem(name: "timeMax", value: iso.string(from: end)),
            URLQueryItem(name: "singleEvents", value: "true"),
            URLQueryItem(name: "orderBy", value: "startTime"),
            URLQueryItem(name: "maxResults", value: "50"),
            URLQueryItem(
                name: "fields",
                value: "items(id,status,summary,description,location,htmlLink,start,end)"
            ),
        ]
        guard let url = components.url else {
            throw GoogleExportError.invalidCalendarURL
        }
        let data = try await oauth.authorizedData(for: URLRequest(url: url))
        do {
            return try JSONDecoder().decode(CalendarEventsResponse.self, from: data)
                .items ?? []
        } catch {
            throw GoogleIntegrationError.invalidResponse("Calendar events JSON")
        }
    }

    private func createDocument(title: String) async throws -> String {
        let url = URL(string: "https://docs.googleapis.com/v1/documents")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["title": title]
        )
        let data = try await oauth.authorizedData(for: request)
        guard
            let response = try? JSONDecoder().decode(CreatedDocument.self, from: data),
            !response.documentID.isEmpty
        else {
            throw GoogleIntegrationError.invalidResponse("Docs create JSON")
        }
        return response.documentID
    }

    private func documentContains(
        documentID: String,
        marker: String
    ) async throws -> Bool {
        let data = try await readDocumentWithTabs(documentID: documentID)
        return data.range(of: Data(marker.utf8)) != nil
    }

    private func ensureDocumentTabs(
        documentID: String,
        preferredSummaryTabID: String?,
        preferredTranscriptTabID: String?
    ) async throws -> GoogleDocumentTabIDs {
        var structure = try await readDocumentStructure(
            documentID: documentID
        )
        let requests = GoogleDocumentTabPlanner.setupRequests(
            tabs: structure.tabs,
            preferredSummaryTabID: preferredSummaryTabID,
            preferredTranscriptTabID: preferredTranscriptTabID
        )
        if !requests.isEmpty {
            try await applyDocumentUpdates(
                documentID: documentID,
                requests: requests,
                requiredRevisionID: structure.revisionID
            )
            structure = try await readDocumentStructure(
                documentID: documentID
            )
        }
        guard
            let tabIDs = GoogleDocumentTabPlanner.resolve(
                tabs: structure.tabs,
                preferredSummaryTabID: preferredSummaryTabID,
                preferredTranscriptTabID: preferredTranscriptTabID
            )
        else {
            throw GoogleIntegrationError.invalidResponse(
                "Docs tab structure JSON"
            )
        }
        return tabIDs
    }

    private func readDocumentStructure(
        documentID: String
    ) async throws -> GoogleDocumentStructure {
        guard
            var components = URLComponents(
                string: "https://docs.googleapis.com/v1/documents/\(documentID)"
            )
        else {
            throw GoogleExportError.invalidDocumentURL
        }
        components.queryItems = [
            URLQueryItem(name: "includeTabsContent", value: "true"),
            URLQueryItem(
                name: "fields",
                value: "revisionId,tabs(tabProperties)"
            ),
        ]
        guard let url = components.url else {
            throw GoogleExportError.invalidDocumentURL
        }
        let data = try await oauth.authorizedData(
            for: URLRequest(url: url)
        )
        do {
            return try GoogleDocumentStructure.decodeAPIResponse(data)
        } catch {
            throw GoogleIntegrationError.invalidResponse(
                "Docs tab structure JSON"
            )
        }
    }

    private func readDocumentWithTabs(
        documentID: String
    ) async throws -> Data {
        guard
            var components = URLComponents(
                string: "https://docs.googleapis.com/v1/documents/\(documentID)"
            )
        else {
            throw GoogleExportError.invalidDocumentURL
        }
        components.queryItems = [
            URLQueryItem(name: "includeTabsContent", value: "true"),
        ]
        guard let url = components.url else {
            throw GoogleExportError.invalidDocumentURL
        }
        return try await oauth.authorizedData(for: URLRequest(url: url))
    }

    private func applyDocumentUpdates(
        documentID: String,
        requests: [[String: Any]],
        requiredRevisionID: String? = nil
    ) async throws {
        guard !requests.isEmpty else { return }
        guard let url = URL(
            string: "https://docs.googleapis.com/v1/documents/\(documentID):batchUpdate"
        ) else {
            throw GoogleExportError.invalidDocumentURL
        }
        var body: [String: Any] = ["requests": requests]
        if let requiredRevisionID {
            body["writeControl"] = [
                "requiredRevisionId": requiredRevisionID,
            ]
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await oauth.authorizedData(for: request)
    }

    private static func documentTitle(
        context: SessionExportContext,
        event: GoogleCalendarEvent?
    ) -> String {
        let base = event?.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (base?.isEmpty == false ? base : nil)
            ?? "Quill meeting \(context.sessionID)"
        return String(title.prefix(200))
    }

}

struct GoogleCalendarEvent: Decodable, Equatable, Sendable {
    struct EventTime: Decodable, Equatable, Sendable {
        let dateTime: String?
        let date: String?
    }

    let id: String
    let status: String?
    let summary: String?
    let description: String?
    let location: String?
    let htmlLink: String?
    let start: EventTime
    let end: EventTime

    var startDate: Date? { Self.parse(start.dateTime) }
    var endDate: Date? { Self.parse(end.dateTime) }

    private static func parse(_ string: String?) -> Date? {
        guard let string else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}

enum GoogleCalendarMatcher {
    static func bestMatch(
        events: [GoogleCalendarEvent],
        recordingStart: Date,
        recordingEnd: Date
    ) -> GoogleCalendarEvent? {
        events
            .filter { $0.status != "cancelled" }
            .compactMap { event -> (GoogleCalendarEvent, TimeInterval, TimeInterval)? in
                guard let start = event.startDate, let end = event.endDate else {
                    return nil
                }
                let overlap = min(recordingEnd, end).timeIntervalSince(
                    max(recordingStart, start)
                )
                guard overlap > 0 else { return nil }
                let startDistance = abs(start.timeIntervalSince(recordingStart))
                return (event, overlap, startDistance)
            }
            .max {
                if $0.1 == $1.1 { return $0.2 > $1.2 }
                return $0.1 < $1.1
            }?
            .0
    }
}

private struct CalendarEventsResponse: Decodable {
    let items: [GoogleCalendarEvent]?
}

private struct CreatedDocument: Decodable {
    let documentID: String

    enum CodingKeys: String, CodingKey {
        case documentID = "documentId"
    }
}

struct GoogleDocumentTabIDs: Equatable, Sendable {
    let summary: String
    let transcript: String
}

struct GoogleDocumentTabDescriptor: Equatable, Sendable {
    let id: String
    let title: String
    let index: Int
}

struct GoogleDocumentStructure: Equatable, Sendable {
    let revisionID: String?
    let tabs: [GoogleDocumentTabDescriptor]

    static func decodeAPIResponse(_ data: Data) throws
        -> GoogleDocumentStructure
    {
        let response = try JSONDecoder().decode(
            GoogleDocumentStructureResponse.self,
            from: data
        )
        guard let tabs = response.tabs, !tabs.isEmpty else {
            throw GoogleIntegrationError.invalidResponse(
                "Docs tab structure JSON"
            )
        }
        return GoogleDocumentStructure(
            revisionID: response.revisionID,
            tabs: tabs.map {
                GoogleDocumentTabDescriptor(
                    id: $0.tabProperties.tabID,
                    title: $0.tabProperties.title ?? "",
                    index: $0.tabProperties.index ?? 0
                )
            }
        )
    }
}

/// Pure planning logic for the non-idempotent tab-creation API. Every retry
/// first reads the server structure, so an ambiguous prior response cannot
/// create a duplicate Transcript tab.
enum GoogleDocumentTabPlanner {
    static let summaryTitle = "Summary"
    static let transcriptTitle = "Transcript"

    static func resolve(
        tabs: [GoogleDocumentTabDescriptor],
        preferredSummaryTabID: String? = nil,
        preferredTranscriptTabID: String? = nil
    ) -> GoogleDocumentTabIDs? {
        guard
            let summary = descriptor(
                preferredID: preferredSummaryTabID,
                title: summaryTitle,
                tabs: tabs
            ),
            let transcript = descriptor(
                preferredID: preferredTranscriptTabID,
                title: transcriptTitle,
                tabs: tabs
            ),
            summary.id != transcript.id
        else { return nil }
        return GoogleDocumentTabIDs(
            summary: summary.id,
            transcript: transcript.id
        )
    }

    static func setupRequests(
        tabs: [GoogleDocumentTabDescriptor],
        preferredSummaryTabID: String? = nil,
        preferredTranscriptTabID: String? = nil
    ) -> [[String: Any]] {
        let sorted = tabs.sorted { $0.index < $1.index }
        let summary = descriptor(
            preferredID: preferredSummaryTabID,
            title: summaryTitle,
            tabs: sorted
        )
        let transcript = descriptor(
            preferredID: preferredTranscriptTabID,
            title: transcriptTitle,
            tabs: sorted
        )
        var requests: [[String: Any]] = []

        if summary == nil {
            if let initial = sorted.first(where: { $0.id != transcript?.id }) {
                requests.append([
                    "updateDocumentTabProperties": [
                        "tabProperties": [
                            "tabId": initial.id,
                            "title": summaryTitle,
                        ],
                        "fields": "title",
                    ],
                ])
            } else {
                requests.append([
                    "addDocumentTab": [
                        "tabProperties": [
                            "title": summaryTitle,
                            "index": 0,
                        ],
                    ],
                ])
            }
        }

        if transcript == nil {
            requests.append([
                "addDocumentTab": [
                    "tabProperties": [
                        "title": transcriptTitle,
                        "index": 1,
                    ],
                ],
            ])
        }
        return requests
    }

    private static func descriptor(
        preferredID: String?,
        title: String,
        tabs: [GoogleDocumentTabDescriptor]
    ) -> GoogleDocumentTabDescriptor? {
        if let preferredID,
            let preferred = tabs.first(where: { $0.id == preferredID })
        {
            return preferred
        }
        return tabs
            .filter { $0.title == title }
            .min { $0.index < $1.index }
    }
}

/// Plans only the missing content writes. Distinct per-tab markers make a
/// response-loss retry safe: a completed tab is never appended a second time.
enum GoogleDocumentContentPlanner {
    static func requests(
        template: GoogleDocumentTemplate,
        tabIDs: GoogleDocumentTabIDs,
        existingDocumentData: Data
    ) -> [[String: Any]] {
        var requests: [[String: Any]] = []
        if !existingDocumentData.contains(
            Data(template.summaryTab.marker.utf8)
        ) {
            requests += template.summaryTab.requests(
                tabID: tabIDs.summary
            )
        }
        if !existingDocumentData.contains(
            Data(template.transcriptTab.marker.utf8)
        ) {
            requests += template.transcriptTab.requests(
                tabID: tabIDs.transcript
            )
        }
        return requests
    }
}

private struct GoogleDocumentStructureResponse: Decodable {
    let revisionID: String?
    let tabs: [GoogleAPITab]?

    enum CodingKeys: String, CodingKey {
        case revisionID = "revisionId"
        case tabs
    }
}

private struct GoogleAPITab: Decodable {
    let tabProperties: GoogleAPITabProperties
}

private struct GoogleAPITabProperties: Decodable {
    let tabID: String
    let title: String?
    let index: Int?

    enum CodingKeys: String, CodingKey {
        case tabID = "tabId"
        case title
        case index
    }
}

private struct SessionExportContext {
    let sessionID: String
    let startedAt: Date
    let endedAt: Date
    let transcript: String
    let transcriptSegments: [GoogleTranscriptSegment]
    let summary: String?

    static func read(from session: URL) throws -> SessionExportContext {
        let metaURL = session.appendingPathComponent("meta.json")
        guard
            let data = try? Data(contentsOf: metaURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let started = parse(json["started"] as? String),
            let ended = parse(json["ended"] as? String)
        else {
            throw GoogleExportError.invalidSessionMetadata(metaURL)
        }
        let transcriptURL = session.appendingPathComponent("transcript.md")
        guard let transcript = try? String(contentsOf: transcriptURL, encoding: .utf8) else {
            throw GoogleExportError.missingTranscript(transcriptURL)
        }
        let transcriptJSON = session.appendingPathComponent("transcript.json")
        let segments: [GoogleTranscriptSegment]
        if let data = try? Data(contentsOf: transcriptJSON),
            let decoded = try? JSONDecoder().decode(
                ExportTranscript.self,
                from: data
            )
        {
            segments = decoded.segments
        } else {
            segments = []
        }
        let summaryURL = session.appendingPathComponent("summary.md")
        let summary = try? String(contentsOf: summaryURL, encoding: .utf8)
        return SessionExportContext(
            sessionID: session.lastPathComponent,
            startedAt: started,
            endedAt: ended,
            transcript: transcript,
            transcriptSegments: segments,
            summary: summary
        )
    }

    private static func parse(_ string: String?) -> Date? {
        guard let string else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}

private struct ExportTranscript: Decodable {
    let segments: [GoogleTranscriptSegment]
}

private struct GoogleDocReceipt: Codable {
    let version: Int
    let status: String
    let documentID: String
    let documentURL: String
    let exportedAt: String?
    let eventID: String?
    let eventSummary: String?
    let summaryTabID: String?
    let transcriptTabID: String?

    enum CodingKeys: String, CodingKey {
        case version
        case status
        case documentID = "document_id"
        case documentURL = "document_url"
        case exportedAt = "exported_at"
        case eventID = "event_id"
        case eventSummary = "event_summary"
        case summaryTabID = "summary_tab_id"
        case transcriptTabID = "transcript_tab_id"
    }

    var result: GoogleExportResult? {
        guard let url = URL(string: documentURL) else { return nil }
        return GoogleExportResult(
            documentID: documentID,
            documentURL: url,
            eventSummary: eventSummary
        )
    }

    static func created(
        documentID: String,
        documentURL: URL,
        event: GoogleCalendarEvent?
    ) -> GoogleDocReceipt {
        GoogleDocReceipt(
            version: 2,
            status: "created",
            documentID: documentID,
            documentURL: documentURL.absoluteString,
            exportedAt: nil,
            eventID: event?.id,
            eventSummary: event?.summary,
            summaryTabID: nil,
            transcriptTabID: nil
        )
    }

    static func tabsReady(
        documentID: String,
        documentURL: URL,
        event: GoogleCalendarEvent?,
        tabIDs: GoogleDocumentTabIDs
    ) -> GoogleDocReceipt {
        GoogleDocReceipt(
            version: 2,
            status: "tabs_ready",
            documentID: documentID,
            documentURL: documentURL.absoluteString,
            exportedAt: nil,
            eventID: event?.id,
            eventSummary: event?.summary,
            summaryTabID: tabIDs.summary,
            transcriptTabID: tabIDs.transcript
        )
    }

    static func exported(
        documentID: String,
        documentURL: URL,
        event: GoogleCalendarEvent?,
        tabIDs: GoogleDocumentTabIDs
    ) -> GoogleDocReceipt {
        GoogleDocReceipt(
            version: 2,
            status: "exported",
            documentID: documentID,
            documentURL: documentURL.absoluteString,
            exportedAt: ISO8601DateFormatter().string(from: Date()),
            eventID: event?.id,
            eventSummary: event?.summary,
            summaryTabID: tabIDs.summary,
            transcriptTabID: tabIDs.transcript
        )
    }

    static func exportedLegacy(
        documentID: String,
        documentURL: URL,
        event: GoogleCalendarEvent?
    ) -> GoogleDocReceipt {
        GoogleDocReceipt(
            version: 1,
            status: "exported",
            documentID: documentID,
            documentURL: documentURL.absoluteString,
            exportedAt: ISO8601DateFormatter().string(from: Date()),
            eventID: event?.id,
            eventSummary: event?.summary,
            summaryTabID: nil,
            transcriptTabID: nil
        )
    }

    static func read(from session: URL) -> GoogleDocReceipt? {
        let url = session.appendingPathComponent(
            AudioRetention.googleExportReceiptFileName
        )
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GoogleDocReceipt.self, from: data)
    }

    func write(to session: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(
            to: session.appendingPathComponent(
                AudioRetention.googleExportReceiptFileName
            ),
            options: .atomic
        )
    }
}
