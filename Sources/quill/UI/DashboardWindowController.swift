import AppKit
import Combine
import Foundation
import SwiftUI

enum DashboardPipelinePhase: Equatable {
    case ready
    case recording
    case transcribing
    case summarizing
    case exporting
    case complete
    case failed

    var activeIndex: Int? {
        switch self {
        case .ready, .failed: return nil
        case .recording: return 0
        case .transcribing: return 1
        case .summarizing: return 2
        case .exporting: return 3
        case .complete: return 4
        }
    }
}

struct DashboardSession: Identifiable, Equatable {
    let id: String
    let url: URL
    let title: String
    let dateText: String
    let durationText: String
    let stageText: String
    let overview: String?
    let transcriptURL: URL?
    let summaryURL: URL?
    let googleDocumentURL: URL?
    let audioStatus: String
}

enum DashboardSessionScanner {
    static func load(
        root: URL,
        retentionDays: Int,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> [DashboardSession] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return entries.compactMap {
            session(
                at: $0,
                retentionDays: retentionDays,
                now: now,
                fileManager: fileManager
            )
        }
        .sorted { $0.id > $1.id }
    }

    private static func session(
        at url: URL,
        retentionDays: Int,
        now: Date,
        fileManager: FileManager
    ) -> DashboardSession? {
        guard
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
            values.isDirectory == true,
            let meta = json(
                at: url.appendingPathComponent("meta.json"),
                fileManager: fileManager
            ),
            let started = parseDate(meta["started"] as? String)
        else { return nil }

        let ended = parseDate(meta["ended"] as? String)
        let duration = meta["duration_seconds"] as? Int
        let google = json(
            at: url.appendingPathComponent("google-doc.json"),
            fileManager: fileManager
        )
        let eventTitle = cleaned(google?["event_summary"] as? String)
        let documentURL = (google?["status"] as? String == "exported")
            ? URL(string: google?["document_url"] as? String ?? "")
            : nil

        let summaryJSONURL = url.appendingPathComponent("summary.json")
        let summary = json(at: summaryJSONURL, fileManager: fileManager)
        let overview = cleaned(summary?["overview"] as? String)
        let summaryURL = url.appendingPathComponent("summary.md")
        let transcriptURL = url.appendingPathComponent("transcript.md")
        let hasTranscript = fileManager.fileExists(atPath: transcriptURL.path)
        let hasSummary = fileManager.fileExists(atPath: summaryURL.path)

        let stage: String
        if documentURL != nil {
            stage = "Google Doc ready"
        } else if hasSummary {
            stage = "Summary ready"
        } else if hasTranscript {
            stage = "Transcript ready"
        } else if ended != nil {
            stage = "Recorded"
        } else {
            stage = "Recording interrupted"
        }

        return DashboardSession(
            id: url.lastPathComponent,
            url: url,
            title: eventTitle ?? "Meeting \(shortDate(started))",
            dateText: fullDate(started),
            durationText: duration.map(durationLabel) ?? "Duration unavailable",
            stageText: stage,
            overview: overview,
            transcriptURL: hasTranscript ? transcriptURL : nil,
            summaryURL: hasSummary ? summaryURL : nil,
            googleDocumentURL: documentURL,
            audioStatus: audioStatus(
                session: url,
                endedAt: ended,
                retentionDays: retentionDays,
                now: now,
                fileManager: fileManager
            )
        )
    }

    private static func audioStatus(
        session: URL,
        endedAt: Date?,
        retentionDays: Int,
        now: Date,
        fileManager: FileManager
    ) -> String {
        let hasAudio = ["mic.caf", "system.caf"].contains {
            fileManager.fileExists(
                atPath: session.appendingPathComponent($0).path
            )
        }
        if !hasAudio {
            return fileManager.fileExists(
                atPath: session.appendingPathComponent("retention.json").path
            )
                ? "Local audio deleted"
                : "No local audio"
        }
        guard retentionDays > 0, let endedAt else {
            return "Local audio retained"
        }
        let deletionDate = endedAt.addingTimeInterval(
            TimeInterval(retentionDays) * 86_400
        )
        let seconds = deletionDate.timeIntervalSince(now)
        guard seconds > 0 else { return "Audio cleanup pending" }
        let days = max(1, Int(ceil(seconds / 86_400)))
        return "Audio deletes in \(days) day\(days == 1 ? "" : "s")"
    }

    private static func json(
        at url: URL,
        fileManager: FileManager
    ) -> [String: Any]? {
        guard fileManager.fileExists(atPath: url.path),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let standard = ISO8601DateFormatter()
        if let date = standard.date(from: value) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [
            .withInternetDateTime,
            .withFractionalSeconds,
        ]
        return fractional.date(from: value)
    }

    private static func cleaned(_ value: String?) -> String? {
        guard
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else { return nil }
        return value
    }

    private static func shortDate(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date,
            dateStyle: .medium,
            timeStyle: .short
        )
    }

    private static func fullDate(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date,
            dateStyle: .full,
            timeStyle: .short
        )
    }

    private static func durationLabel(_ seconds: Int) -> String {
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return minutes > 0 ? "\(minutes)m" : "<1m"
    }
}

@MainActor
final class DashboardModel: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed = "0:00"
    @Published private(set) var pipelinePhase: DashboardPipelinePhase = .ready
    @Published private(set) var pipelineText = "Ready for your next meeting"
    @Published private(set) var recordingError: String?
    @Published private(set) var recentSessions: [DashboardSession] = []

    let root: URL
    let retentionDays: Int
    let summariesEnabled: Bool
    let googleEnabled: Bool
    var onToggleRecording: (() -> Void)?

    init(root: URL) {
        self.root = root
        let retention = Config.audioRetentionPolicy()
        retentionDays = retention.audioDays
        summariesEnabled = Config.summarizationEnabled()
        googleEnabled = Config.googleIntegrationSettings().enabled
        refreshSessions()
    }

    func toggleRecording() {
        recordingError = nil
        onToggleRecording?()
    }

    func updateRecording(recording: Bool, elapsed: String?) {
        isRecording = recording
        self.elapsed = elapsed ?? "0:00"
        if recording {
            pipelinePhase = .recording
            pipelineText = "Recording microphone and system audio"
        }
    }

    func updatePipeline(
        phase: DashboardPipelinePhase,
        text: String
    ) {
        pipelinePhase = phase
        pipelineText = text
        if phase == .complete || phase == .ready {
            refreshSessions()
        }
    }

    func showRecordingError(_ message: String) {
        recordingError = message
        pipelinePhase = .failed
        pipelineText = "Recording could not start"
    }

    func refreshSessions() {
        recentSessions = DashboardSessionScanner.load(
            root: root,
            retentionDays: retentionDays
        )
    }

    func openRecordingsFolder() {
        try? FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.open(root)
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class DashboardWindowController: NSWindowController,
    NSWindowDelegate
{
    let model: DashboardModel

    init(root: URL) {
        model = DashboardModel(root: root)
        let content = QuillDashboardView(model: model)
        let hosting = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Quill"
        window.setContentSize(NSSize(width: 940, height: 680))
        window.minSize = NSSize(width: 780, height: 560)
        window.styleMask = [
            .titled,
            .closable,
            .miniaturizable,
            .resizable,
        ]
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        model.refreshSessions()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

private enum QuillPalette {
    static let paper = Color(
        nsColor: NSColor(
            name: nil,
            dynamicProvider: { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(
                        calibratedRed: 0.085,
                        green: 0.082,
                        blue: 0.074,
                        alpha: 1
                    )
                    : NSColor(
                        calibratedRed: 0.972,
                        green: 0.965,
                        blue: 0.940,
                        alpha: 1
                    )
            }
        )
    )
    static let leaf = Color(
        nsColor: NSColor(
            name: nil,
            dynamicProvider: { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(
                        calibratedRed: 0.74,
                        green: 0.72,
                        blue: 0.65,
                        alpha: 1
                    )
                    : NSColor(
                        calibratedRed: 0.16,
                        green: 0.15,
                        blue: 0.13,
                        alpha: 1
                    )
            }
        )
    )
    static let graphite = Color.secondary
    static let hairline = Color.primary.opacity(0.12)
    static let inset = Color.primary.opacity(0.035)
    static let control = Color(
        nsColor: NSColor(
            name: nil,
            dynamicProvider: { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(
                        calibratedRed: 0.34,
                        green: 0.33,
                        blue: 0.29,
                        alpha: 1
                    )
                    : NSColor(
                        calibratedRed: 0.16,
                        green: 0.15,
                        blue: 0.13,
                        alpha: 1
                    )
            }
        )
    )
    static let wax = Color(
        nsColor: NSColor(
            calibratedRed: 0.76,
            green: 0.17,
            blue: 0.13,
            alpha: 1
        )
    )
    static let moss = Color(
        nsColor: NSColor(
            calibratedRed: 0.28,
            green: 0.48,
            blue: 0.31,
            alpha: 1
        )
    )
}

private struct QuillDashboardView: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                header
                recorder
                pipeline
                recentMeetings
            }
            .padding(.horizontal, 40)
            .padding(.top, 30)
            .padding(.bottom, 40)
        }
        .background(QuillPalette.paper)
        .frame(minWidth: 780, minHeight: 560)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "pencil.and.scribble")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(QuillPalette.leaf)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Quill")
                    .font(.system(size: 22, weight: .semibold))
                Text("Your local meeting notebook")
                    .font(.subheadline)
                    .foregroundStyle(QuillPalette.graphite)
            }
            Spacer()
            Label("Local first", systemImage: "lock.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(QuillPalette.graphite)
            Button("Open recordings") {
                model.openRecordingsFolder()
            }
            .buttonStyle(.bordered)
        }
    }

    private var recorder: some View {
        HStack(alignment: .center, spacing: 32) {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.isRecording ? "Meeting in progress" : "Ready to record")
                    .font(.system(size: 28, weight: .semibold))
                Text(
                    model.isRecording
                        ? "Your microphone and meeting audio are being saved as separate local tracks."
                        : "Capture your microphone and system audio with one control."
                )
                .font(.body)
                .foregroundStyle(QuillPalette.graphite)
                .fixedSize(horizontal: false, vertical: true)

                if let error = model.recordingError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(QuillPalette.wax)
                        .padding(.top, 4)
                }
            }

            Spacer(minLength: 16)

            VStack(alignment: .trailing, spacing: 12) {
                Text(model.elapsed)
                    .font(.system(size: 34, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        model.isRecording ? QuillPalette.wax : QuillPalette.leaf
                    )
                    .accessibilityLabel("Recording time \(model.elapsed)")

                Button {
                    model.toggleRecording()
                } label: {
                    Label(
                        model.isRecording ? "Stop recording" : "Start recording",
                        systemImage: model.isRecording ? "stop.fill" : "record.circle"
                    )
                    .frame(minWidth: 150)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(
                    model.isRecording ? QuillPalette.wax : QuillPalette.control
                )
                .keyboardShortcut("r", modifiers: [.command])
            }
        }
        .padding(28)
        .background(
            model.isRecording
                ? QuillPalette.wax.opacity(0.055)
                : QuillPalette.inset
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(
                    model.isRecording
                        ? QuillPalette.wax.opacity(0.38)
                        : QuillPalette.hairline,
                    lineWidth: 1
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var pipeline: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Meeting spine")
                    .font(.headline)
                Spacer()
                Text(model.pipelineText)
                    .font(.callout)
                    .foregroundStyle(
                        model.pipelinePhase == .failed
                            ? QuillPalette.wax
                            : QuillPalette.graphite
                    )
            }

            PipelineSpine(phase: model.pipelinePhase)

            HStack(spacing: 0) {
                trustFact(
                    title: "Summary",
                    value: model.summariesEnabled ? "Apple · on-device" : "Off"
                )
                Divider().frame(height: 30)
                trustFact(
                    title: "Google Docs",
                    value: model.googleEnabled ? "Export enabled" : "Local only"
                )
                Divider().frame(height: 30)
                trustFact(
                    title: "Raw audio",
                    value:
                        model.retentionDays > 0
                        ? "\(model.retentionDays)-day local retention"
                        : "Kept locally"
                )
            }
            .padding(.top, 4)
        }
    }

    private func trustFact(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(QuillPalette.graphite)
            Text(value)
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
    }

    private var recentMeetings: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Meeting history")
                    .font(.headline)
                Spacer()
                Button("Refresh") {
                    model.refreshSessions()
                }
                .buttonStyle(.plain)
                .foregroundStyle(QuillPalette.graphite)
            }

            if model.recentSessions.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .font(.system(size: 28))
                        .foregroundStyle(QuillPalette.graphite)
                    Text("No meetings yet")
                        .font(.headline)
                    Text("Start a short recording to test the complete local workflow.")
                        .font(.callout)
                        .foregroundStyle(QuillPalette.graphite)
                    Button("Start your first recording") {
                        model.toggleRecording()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(QuillPalette.control)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .background(QuillPalette.inset)
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(QuillPalette.hairline, lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(model.recentSessions) { session in
                        MeetingRow(
                            session: session,
                            open: model.open
                        )
                        if session.id != model.recentSessions.last?.id {
                            Divider().opacity(0.55)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .background(QuillPalette.inset)
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(QuillPalette.hairline, lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

private struct PipelineSpine: View {
    let phase: DashboardPipelinePhase
    private let stages = [
        ("Capture", "waveform"),
        ("Transcript", "text.alignleft"),
        ("Local summary", "apple.logo"),
        ("Google Doc", "doc.text"),
        ("Audio expires", "clock.arrow.circlepath"),
    ]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
                if index > 0 {
                    Rectangle()
                        .fill(lineColor(before: index))
                        .frame(height: 1)
                }
                VStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(circleFill(at: index))
                            .frame(width: 30, height: 30)
                        Circle()
                            .stroke(circleBorder(at: index), lineWidth: 1)
                            .frame(width: 30, height: 30)
                        Image(systemName: stage.1)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(iconColor(at: index))
                    }
                    Text(stage.0)
                        .font(.caption)
                        .foregroundStyle(
                            isActive(index)
                                ? QuillPalette.leaf
                                : QuillPalette.graphite
                        )
                        .lineLimit(1)
                }
                .frame(minWidth: 86)
            }
        }
    }

    private func isActive(_ index: Int) -> Bool {
        phase.activeIndex == index
    }

    private func isComplete(_ index: Int) -> Bool {
        guard let active = phase.activeIndex else { return false }
        return active > index || phase == .complete
    }

    private func circleFill(at index: Int) -> Color {
        if isActive(index) {
            return phase == .recording
                ? QuillPalette.wax
                : QuillPalette.control
        }
        if isComplete(index) { return QuillPalette.moss }
        return Color.clear
    }

    private func circleBorder(at index: Int) -> Color {
        isActive(index) || isComplete(index)
            ? Color.clear
            : QuillPalette.hairline
    }

    private func iconColor(at index: Int) -> Color {
        isActive(index) || isComplete(index)
            ? Color.white
            : QuillPalette.graphite
    }

    private func lineColor(before index: Int) -> Color {
        isComplete(index - 1) ? QuillPalette.moss : QuillPalette.hairline
    }
}

private struct MeetingRow: View {
    let session: DashboardSession
    let open: (URL) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(session.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(session.stageText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(QuillPalette.moss)
                }
                Text("\(session.dateText) · \(session.durationText)")
                    .font(.caption)
                    .foregroundStyle(QuillPalette.graphite)
                    .lineLimit(1)
                if let overview = session.overview {
                    Text(overview)
                        .font(.callout)
                        .foregroundStyle(QuillPalette.graphite)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 16)

            VStack(alignment: .trailing, spacing: 8) {
                Text(session.audioStatus)
                    .font(.caption)
                    .foregroundStyle(QuillPalette.graphite)
                HStack(spacing: 10) {
                    if let transcript = session.transcriptURL {
                        Button("Transcript") { open(transcript) }
                            .buttonStyle(.plain)
                    }
                    if let summary = session.summaryURL {
                        Button("Summary") { open(summary) }
                            .buttonStyle(.plain)
                    }
                    if let document = session.googleDocumentURL {
                        Button("Google Doc") { open(document) }
                            .buttonStyle(.plain)
                    }
                    Button("Folder") { open(session.url) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 16)
    }
}
