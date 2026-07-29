import AVFoundation
import FluidAudio
import Foundation

enum CheckStatus {
    case ok
    case warn(String)
    case fail(String)
}

struct Check {
    let name: String
    let status: CheckStatus
    let remediation: String?
}

enum DoctorReport {
    static func run(recordingsRoot: URL) -> [Check] {
        [
            checkMicrophone(),
            checkSystemAudio(),
            checkRecordingsRoot(recordingsRoot),
            checkTranscription(),
            checkSummarization(),
            checkGoogle(),
            checkRetention(),
        ]
    }

    static func checkMicrophone() -> Check {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return Check(name: "microphone", status: .ok, remediation: nil)
        case .notDetermined:
            return Check(
                name: "microphone",
                status: .warn("not yet requested — will prompt on first recording"),
                remediation: "start a recording once; macOS will prompt"
            )
        case .denied, .restricted:
            return Check(
                name: "microphone",
                status: .fail("denied"),
                remediation: "System Settings → Privacy & Security → Microphone → enable for quill (or your terminal)"
            )
        @unknown default:
            return Check(name: "microphone", status: .fail("unknown state"), remediation: nil)
        }
    }

    /// There is no public API to query the system-audio-capture TCC state
    /// without side effects, so all we can do is describe the flow.
    static func checkSystemAudio() -> Check {
        Check(
            name: "system audio",
            status: .warn("state unknowable until first use — will prompt on first recording"),
            remediation: "if recordings come out silent: System Settings → Privacy & Security → Screen & System Audio Recording"
        )
    }

    static func checkRecordingsRoot(_ root: URL) -> Check {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            return Check(
                name: "recordings folder",
                status: .fail("can't create \(root.path)"),
                remediation: "check permissions on the parent directory"
            )
        }
        guard FileManager.default.isWritableFile(atPath: root.path) else {
            return Check(
                name: "recordings folder",
                status: .fail("\(root.path) is not writable"),
                remediation: "check permissions on the directory"
            )
        }
        return Check(name: "recordings folder", status: .ok, remediation: nil)
    }

    /// Never discover a missing model after an important meeting: report
    /// whether the parakeet models are already in FluidAudio's cache.
    static func checkTranscription() -> Check {
        guard Config.transcriptionEnabled() else {
            return Check(
                name: "transcription",
                status: .warn("disabled in config"),
                remediation: nil
            )
        }
        let cache = AsrModels.defaultCacheDirectory(for: .v2)
        if AsrModels.modelsExist(at: cache, version: .v2) {
            return Check(name: "transcription", status: .ok, remediation: nil)
        }
        return Check(
            name: "transcription",
            status: .warn("parakeet models not downloaded (~600 MB)"),
            remediation: "downloads automatically on first transcription — record a short test session while online"
        )
    }

    static func checkRetention() -> Check {
        let policy = Config.audioRetentionPolicy()
        guard policy.isEnabled else {
            return Check(
                name: "audio retention",
                status: .warn("disabled — raw recordings are kept indefinitely"),
                remediation: "set retention.audio_days to 7 in \(Config.path.path)"
            )
        }
        var requirements: [String] = []
        if policy.requireTranscript { requirements.append("transcript required") }
        if policy.requireGoogleExport { requirements.append("Google export required") }
        let suffix = requirements.isEmpty ? "" : "; \(requirements.joined(separator: ", "))"
        return Check(
            name: "audio retention (\(policy.audioDays) days\(suffix))",
            status: .ok,
            remediation: nil
        )
    }

    static func checkSummarization() -> Check {
        guard Config.summarizationEnabled() else {
            return Check(
                name: "on-device summary",
                status: .warn("disabled in config"),
                remediation:
                    "set summarization.enabled to true in \(Config.path.path)"
            )
        }
        let configured = Config.summarizationEngine()
        if configured != "apple" {
            return Check(
                name: "on-device summary",
                status: .warn("unknown engine \"\(configured)\""),
                remediation: "set summarization.engine to \"apple\""
            )
        }
        let availability = AppleFoundationSummarizer.availabilityDescription()
        guard availability == "available" else {
            return Check(
                name: "on-device summary",
                status: .warn(availability),
                remediation:
                    "enable Apple Intelligence and allow its model download to finish"
            )
        }
        return Check(
            name: "on-device summary (Apple Foundation Models)",
            status: .ok,
            remediation: nil
        )
    }

    static func checkGoogle() -> Check {
        let settings = Config.googleIntegrationSettings()
        guard settings.enabled else {
            return Check(
                name: "Google export",
                status: .warn("disabled — transcripts stay on this Mac"),
                remediation: nil
            )
        }
        let client: GoogleOAuthClient
        do {
            client = try GoogleOAuthClient.read(from: settings.oauthClientFile)
        } catch {
            return Check(
                name: "Google export",
                status: .warn("\(error)"),
                remediation: "download a Desktop OAuth client JSON from Google Cloud"
            )
        }
        do {
            guard let tokens = try GoogleTokenStore.load(clientID: client.clientID),
                tokens.isAccessTokenValid() || tokens.hasUsableRefreshToken
            else {
                return Check(
                    name: "Google export",
                    status: .warn("configured but not authorized"),
                    remediation: "run `quill google auth`"
                )
            }
        } catch {
            return Check(
                name: "Google export",
                status: .warn("\(error)"),
                remediation: "open Keychain Access and check the Quill Google token"
            )
        }
        return Check(
            name: "Google export (Calendar → Docs)",
            status: .ok,
            remediation: nil
        )
    }

    static func print(_ checks: [Check]) {
        for c in checks {
            let (mark, label): (String, String) = {
                switch c.status {
                case .ok: return ("✓", "ok")
                case .warn(let msg): return ("!", msg)
                case .fail(let msg): return ("✗", msg)
                }
            }()
            Swift.print("\(mark) \(c.name): \(label)")
            if let r = c.remediation {
                Swift.print("    → \(r)")
            }
        }
    }

    /// True if no checks are in a hard-fail state. Warnings don't block.
    static func allOK(_ checks: [Check]) -> Bool {
        checks.allSatisfy {
            if case .fail = $0.status { return false }
            return true
        }
    }
}
