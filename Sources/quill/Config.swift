import Foundation

/// Optional user config at ~/.config/quill/config.json:
///
///     {
///       "recordings_dir": "~/Recordings",
///       "transcription": { "enabled": true, "engine": "parakeet" },
///       "summarization": { "enabled": true, "engine": "apple" },
///       "mic_voice_processing": true,
///       "retention": {
///         "audio_days": 7,
///         "require_transcript": true,
///         "require_google_export": false
///       },
///       "google": {
///         "enabled": false,
///         "oauth_client_file": "~/.config/quill/google-oauth.json",
///         "calendar_id": "primary",
///         "include_event_description": true
///       },
///       "on_stop": "my-hook"
///     }
///
/// Resolution order for the recordings root: --out flag > config file >
/// ~/Recordings. `on_stop` is a shell command spawned with the session
/// directory as its argument — after the transcript is written, or right
/// after recording when transcription is disabled.
enum Config {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/config.json")

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Recordings", isDirectory: true)

    /// The configured recordings root, or nil if no config file / no key.
    static func recordingsDir() -> URL? {
        guard let dir = load()?["recordings_dir"] as? String, !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Shell command to spawn after each session's transcript is written (or
    /// after recording, if transcription is disabled), or nil.
    static func onStop() -> String? {
        guard let cmd = load()?["on_stop"] as? String, !cmd.isEmpty else { return nil }
        return cmd
    }

    /// Whether finished recordings are transcribed automatically. Default on.
    static func transcriptionEnabled() -> Bool {
        transcription()?["enabled"] as? Bool ?? true
    }

    /// Configured engine name. Only "parakeet" ships today; the coordinator
    /// warns and falls back for anything else.
    static func transcriptionEngine() -> String {
        transcription()?["engine"] as? String ?? "parakeet"
    }

    private static func transcription() -> [String: Any]? {
        load()?["transcription"] as? [String: Any]
    }

    /// Whether a meeting summary is generated after transcription. Off by
    /// default so existing installs do not begin model work unexpectedly.
    static func summarizationEnabled() -> Bool {
        summarization()?["enabled"] as? Bool ?? false
    }

    /// The only supported summarizer is Apple's on-device Foundation Models
    /// framework. Unknown values are reported and safely fall back to Apple.
    static func summarizationEngine() -> String {
        summarization()?["engine"] as? String ?? "apple"
    }

    private static func summarization() -> [String: Any]? {
        load()?["summarization"] as? [String: Any]
    }

    /// Apple voice processing (acoustic echo cancellation) on the mic, so
    /// speaker playback doesn't bleed into the mic track and get transcribed
    /// as "me". Default off — the live voice unit ducks all other playback,
    /// and on headphones there's no echo to cancel anyway. Set true when
    /// recording meetings through the speakers.
    static func micVoiceProcessing() -> Bool {
        load()?["mic_voice_processing"] as? Bool ?? false
    }

    /// Raw meeting audio is retained for seven days by default. Cleanup never
    /// removes transcripts or metadata, and waits for a completed transcript
    /// unless explicitly configured otherwise.
    static func audioRetentionPolicy() -> AudioRetentionPolicy {
        let config = load()?["retention"] as? [String: Any]
        let days = config?["audio_days"] as? Int ?? 7
        return AudioRetentionPolicy(
            audioDays: max(0, days),
            requireTranscript: config?["require_transcript"] as? Bool ?? true,
            requireGoogleExport:
                config?["require_google_export"] as? Bool
                ?? googleIntegrationSettings().enabled
        )
    }

    /// Google integration is opt-in. The OAuth client file is the "Desktop
    /// app" JSON downloaded from Google Cloud; user tokens never live in this
    /// config and are stored in the macOS Keychain instead.
    static func googleIntegrationSettings() -> GoogleIntegrationSettings {
        let config = load()?["google"] as? [String: Any]
        let defaultClientFile = "~/.config/quill/google-oauth.json"
        let configuredClientFile =
            config?["oauth_client_file"] as? String ?? defaultClientFile
        let calendarID = config?["calendar_id"] as? String ?? "primary"
        return GoogleIntegrationSettings(
            enabled: config?["enabled"] as? Bool ?? false,
            oauthClientFile: URL(
                fileURLWithPath: (configuredClientFile as NSString).expandingTildeInPath
            ),
            calendarID: calendarID.isEmpty ? "primary" : calendarID,
            includeEventDescription:
                config?["include_event_description"] as? Bool ?? true
        )
    }

    /// Parse the config file. A malformed config is reported on stderr rather
    /// than silently ignored — recordings landing in an unexpected place is
    /// worse than a warning.
    private static func load() -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        guard
            let data = try? Data(contentsOf: path),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            FileHandle.standardError.write(Data(
                "warning: \(path.path) is not valid JSON — ignoring config\n".utf8
            ))
            return nil
        }
        return json
    }

    /// Resolve the recordings root from an optional CLI override.
    static func resolveRoot(cliOverride: String?) -> URL {
        if let cliOverride {
            return URL(
                fileURLWithPath: (cliOverride as NSString).expandingTildeInPath,
                isDirectory: true
            )
        }
        return recordingsDir() ?? defaultRoot
    }
}
