import AppKit
import ArgumentParser
import Foundation

/// `NSApplication.run()` owns the main thread for the lifetime of the app.
/// Work enqueued onto Swift's main executor from background actors would wait
/// behind that call forever, so UI callbacks enter through AppKit's run loop.
private func performOnAppRunLoop(
    _ operation: @escaping @MainActor @Sendable () -> Void
) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            operation()
        }
    }
}

@main
struct Quill: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        subcommands: [
            Run.self,
            Doctor.self,
            SummarizeCommand.self,
            RetentionCommand.self,
            GoogleCommand.self,
            Install.self,
        ],
        defaultSubcommand: Run.self
    )
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the menu-bar daemon (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    mutating func run() async throws {
        let outputOverride = out
        try await MainActor.run {
            try Self.runMain(outputOverride: outputOverride)
        }
    }

    @MainActor
    private static func runMain(outputOverride: String?) throws {
        let root = Config.resolveRoot(cliOverride: outputOverride)

        // Non-blocking: permissions prompt on first recording, so warnings at
        // startup are informational, not fatal.
        let checks = DoctorReport.run(recordingsRoot: root)
        if !DoctorReport.allOK(checks) {
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
            throw ExitCode(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = AppController(root: root)

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            MainActor.assumeIsolated { controller.shutdown() }
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        FileHandle.standardError.write(Data(
            "quill up · recordings → \(root.path) · ^C to quit\n".utf8
        ))
        app.run()
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    func run() throws {
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

struct SummarizeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "summarize",
        abstract: "Generate a private, on-device Apple summary for one transcript."
    )

    @Argument(help: "Session directory containing transcript.json.")
    var session: String

    @Flag(name: .long, help: "Replace an existing summary.")
    var force = false

    mutating func run() async throws {
        let expanded = (session as NSString).expandingTildeInPath
        let sessionURL = URL(fileURLWithPath: expanded, isDirectory: true)
        print("Summarizing locally with Apple Foundation Models…")
        let coordinator = SummarizationCoordinator(enabled: true)
        let summary = try await coordinator.summarize(
            session: sessionURL,
            force: force
        )
        print("Summary: \(sessionURL.appendingPathComponent("summary.md").path)")
        print("Engine: \(summary.engine) (\(summary.model))")
    }
}

struct RetentionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "retention",
        abstract: "Inspect or apply the raw-audio retention policy."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Option(name: .long, help: "Override retention days for this run; 0 disables cleanup.")
    var days: Int?

    @Flag(name: .long, help: "Report eligible audio without deleting it.")
    var dryRun = false

    func run() throws {
        if let days, days < 0 {
            throw ValidationError("--days must be 0 or greater")
        }
        var policy = Config.audioRetentionPolicy()
        if let days {
            policy.audioDays = days
        }
        guard policy.isEnabled else {
            print("audio retention disabled")
            return
        }

        let root = Config.resolveRoot(cliOverride: out)
        let report = AudioRetention.cleanup(
            root: root,
            policy: policy,
            dryRun: dryRun
        )
        report.printSummary(dryRun: dryRun)
        if !report.failures.isEmpty {
            throw ExitCode(1)
        }
    }
}

struct GoogleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "google",
        abstract: "Authorize, inspect, or run the Google Calendar → Docs export.",
        subcommands: [
            GoogleAuthCommand.self,
            GoogleStatusCommand.self,
            GoogleExportCommand.self,
            GoogleLogoutCommand.self,
        ]
    )
}

struct GoogleAuthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Authorize Quill in the system browser and store the token in Keychain."
    )

    mutating func run() async throws {
        let settings = Config.googleIntegrationSettings()
        _ = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        print("Opening Google authorization in your browser.")
        print("Requested access: Quill-created Drive files and owned calendar events (read-only).")
        let google = GoogleExportCoordinator(settings: settings)
        try await google.authorizeInteractively()
        print("Google authorization saved in macOS Keychain.")
        if !settings.enabled {
            print("Google export is still disabled; set google.enabled to true in \(Config.path.path).")
        }
    }
}

struct GoogleStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show Google configuration and authorization status."
    )

    mutating func run() async throws {
        let settings = Config.googleIntegrationSettings()
        print("export: \(settings.enabled ? "enabled" : "disabled")")
        print("OAuth client: \(settings.oauthClientFile.path)")
        print("calendar: \(settings.calendarID)")
        guard FileManager.default.fileExists(atPath: settings.oauthClientFile.path) else {
            print("authorization: not configured")
            return
        }
        let google = GoogleExportCoordinator(settings: settings)
        let authorized = try await google.isAuthorized()
        print("authorization: \(authorized ? "ready (macOS Keychain)" : "not authorized")")
    }
}

struct GoogleExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Export one completed local session to a Google Doc."
    )

    @Argument(help: "Session directory containing meta.json and transcript.md.")
    var session: String

    mutating func run() async throws {
        let expanded = (session as NSString).expandingTildeInPath
        let sessionURL = URL(fileURLWithPath: expanded, isDirectory: true)
        if Config.summarizationEnabled() {
            do {
                let summarization = SummarizationCoordinator(enabled: true)
                _ = try await summarization.summarize(session: sessionURL)
            } catch {
                FileHandle.standardError.write(Data(
                    "warning: on-device summary failed (\(error)); exporting transcript without it\n".utf8
                ))
            }
        }
        let google = GoogleExportCoordinator(
            settings: Config.googleIntegrationSettings()
        )
        let result = try await google.export(session: sessionURL)
        print("Google Doc: \(result.documentURL.absoluteString)")
        if let event = result.eventSummary {
            print("Calendar match: \(event)")
        } else {
            print("Calendar match: none; used the local session name")
        }
    }
}

struct GoogleLogoutCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logout",
        abstract: "Remove Quill's Google OAuth token from macOS Keychain."
    )

    mutating func run() async throws {
        let google = GoogleExportCoordinator(
            settings: Config.googleIntegrationSettings()
        )
        try await google.logout()
        print("Google authorization removed from macOS Keychain.")
    }
}

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    private let root: URL
    private let menuBar = MenuBarController()
    private let dashboard: DashboardWindowController
    private let transcription = TranscriptionCoordinator()
    private let retention = AudioRetentionCoordinator()
    private var session: RecordingSession?
    private var ticker: Timer?
    private var retentionTimer: Timer?

    init(root: URL) {
        self.root = root
        dashboard = DashboardWindowController(root: root)
        dashboard.model.onToggleRecording = { [weak self] in self?.toggle() }
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenDashboard = { [weak self] in self?.dashboard.show() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.update(recording: false, elapsed: nil)
        dashboard.model.updateRecording(recording: false, elapsed: nil)

        let statusHandler: @Sendable (TranscriptionCoordinator.Status) -> Void = {
            [weak self] status in
            performOnAppRunLoop { [weak self] in
                self?.showTranscription(status)
            }
        }
        Task.detached { [transcription, root, statusHandler] in
            await transcription.setStatusHandler(statusHandler)
            await transcription.resumePending(root: root)
            await transcription.resumePendingSummaries(root: root)
            await transcription.resumeGoogleExports(root: root)
        }

        runRetentionCleanup()
        retentionTimer = Timer.scheduledTimer(
            withTimeInterval: AudioRetention.periodicInterval,
            repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.runRetentionCleanup() }
        }
        dashboard.show()
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        retentionTimer?.invalidate()
        retentionTimer = nil
        stopSession()
        NSApp.terminate(nil)
    }

    private func toggle() {
        if session == nil {
            startSession()
        } else {
            stopSession()
        }
    }

    private func startSession() {
        do {
            let newSession = try RecordingSession(root: root)
            try newSession.start()
            session = newSession
            FileHandle.standardError.write(Data("● recording → \(newSession.dir.path)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
            dashboard.model.showRecordingError("\(error)")
            notifyUser(title: "quill — recording failed", body: "\(error)")
            return
        }

        menuBar.update(recording: true, elapsed: "0:00")
        dashboard.model.updateRecording(recording: true, elapsed: "0:00")
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stopSession() {
        guard let session else { return }
        session.stop()
        let elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        FileHandle.standardError.write(Data(
            "○ stopped · \(elapsed) · \(session.dir.path)\n".utf8
        ))
        self.session = nil
        ticker?.invalidate()
        ticker = nil
        menuBar.update(recording: false, elapsed: nil)
        dashboard.model.updateRecording(recording: false, elapsed: nil)
        dashboard.model.updatePipeline(
            phase: .transcribing,
            text: "Preparing the local transcript"
        )
        dashboard.model.refreshSessions()

        let dir = session.dir
        Task.detached { [transcription, dir] in
            await transcription.enqueue(dir)
        }
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
            dashboard.model.updatePipeline(
                phase: .complete,
                text: "Meeting notes are ready"
            )
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? "transcribing \(name) · \(queued) queued" : "transcribing \(name)"
            )
            dashboard.model.updatePipeline(
                phase: .transcribing,
                text:
                    queued > 0
                    ? "Transcribing locally · \(queued) queued"
                    : "Transcribing locally"
            )
        case .summarizing(let name):
            menuBar.updateTranscription("summarizing \(name) · on-device")
            dashboard.model.updatePipeline(
                phase: .summarizing,
                text: "Summarizing with Apple on-device"
            )
        case .exporting(let name):
            menuBar.updateTranscription("exporting \(name) · Google Docs")
            dashboard.model.updatePipeline(
                phase: .exporting,
                text: "Creating the formatted Google Doc"
            )
        case .failed(let name):
            menuBar.updateTranscription("transcription failed · \(name)")
            dashboard.model.updatePipeline(
                phase: .failed,
                text: "Transcription failed · \(name)"
            )
        }
        dashboard.model.refreshSessions()
    }

    private func tick() {
        guard let session else { return }
        let elapsed = Self.format(
            Date().timeIntervalSince(session.startedAt)
        )
        menuBar.update(
            recording: true,
            elapsed: elapsed
        )
        dashboard.model.updateRecording(recording: true, elapsed: elapsed)
    }

    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private func runRetentionCleanup() {
        let policy = Config.audioRetentionPolicy()
        guard policy.isEnabled else { return }
        Task.detached { [retention, root] in
            let report = await retention.cleanup(root: root, policy: policy)
            report.logIfNeeded()
        }
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
