import Foundation

struct AudioRetentionPolicy: Equatable, Sendable {
    var audioDays: Int
    let requireTranscript: Bool
    let requireGoogleExport: Bool

    var isEnabled: Bool { audioDays > 0 }
}

struct AudioRetentionReport: Sendable {
    var scannedSessions = 0
    var expiredSessions = 0
    var eligibleSessions = 0
    var eligibleFiles = 0
    var cleanedSessions = 0
    var deletedFiles = 0
    var reclaimableBytes: Int64 = 0
    var reclaimedBytes: Int64 = 0
    var waitingForTranscript = 0
    var waitingForGoogleExport = 0
    var failures: [String] = []

    func printSummary(dryRun: Bool) {
        let verb = dryRun ? "would delete" : "deleted"
        Swift.print(
            "retention: \(scannedSessions) sessions scanned · "
                + "\(eligibleSessions) eligible · \(verb) "
                + "\(dryRun ? eligibleFiles : deletedFiles) file(s)"
        )
        let bytes = dryRun ? reclaimableBytes : reclaimedBytes
        Swift.print("space: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
        if waitingForTranscript > 0 {
            Swift.print("waiting for transcript: \(waitingForTranscript)")
        }
        if waitingForGoogleExport > 0 {
            Swift.print("waiting for Google export: \(waitingForGoogleExport)")
        }
        for failure in failures {
            Swift.print("error: \(failure)")
        }
    }

    func logIfNeeded() {
        guard cleanedSessions > 0 || !failures.isEmpty else { return }
        var message =
            "retention: deleted \(deletedFiles) audio file(s) from "
            + "\(cleanedSessions) session(s), reclaimed "
            + ByteCountFormatter.string(fromByteCount: reclaimedBytes, countStyle: .file)
            + "\n"
        if !failures.isEmpty {
            message += failures.map { "retention error: \($0)\n" }.joined()
        }
        FileHandle.standardError.write(Data(message.utf8))
    }

}

enum AudioRetention {
    static let periodicInterval: TimeInterval = 6 * 60 * 60
    static let receiptFileName = "retention.json"
    static let googleExportReceiptFileName = "google-doc.json"

    private static let audioFileNames = ["mic.caf", "system.caf"]

    static func cleanup(
        root: URL,
        policy: AudioRetentionPolicy,
        now: Date = Date(),
        dryRun: Bool = false,
        fileManager: FileManager = .default
    ) -> AudioRetentionReport {
        var report = AudioRetentionReport()
        guard policy.isEnabled else { return report }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            )
        } catch {
            if fileManager.fileExists(atPath: root.path) {
                report.failures.append("can't scan \(root.path): \(error)")
            }
            return report
        }

        let ttl = TimeInterval(policy.audioDays) * 24 * 60 * 60
        for session in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let values = try session.resourceValues(forKeys: keys)
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            } catch {
                report.failures.append("can't inspect \(session.lastPathComponent): \(error)")
                continue
            }

            let metaURL = session.appendingPathComponent("meta.json")
            guard fileManager.fileExists(atPath: metaURL.path) else { continue }
            report.scannedSessions += 1

            guard let endedAt = sessionEndedAt(metaURL: metaURL) else {
                report.failures.append("\(session.lastPathComponent): invalid ended timestamp")
                continue
            }
            guard now.timeIntervalSince(endedAt) >= ttl else { continue }
            report.expiredSessions += 1

            if policy.requireTranscript,
                !fileManager.fileExists(
                    atPath: session.appendingPathComponent("transcript.json").path
                )
            {
                report.waitingForTranscript += 1
                continue
            }
            if policy.requireGoogleExport, !googleExportSucceeded(session: session) {
                report.waitingForGoogleExport += 1
                continue
            }

            let audioFiles = audioFileNames
                .map { session.appendingPathComponent($0) }
                .filter { fileManager.fileExists(atPath: $0.path) }
            guard !audioFiles.isEmpty else { continue }
            report.eligibleSessions += 1
            report.eligibleFiles += audioFiles.count

            let bytes = audioFiles.reduce(Int64(0)) { total, url in
                total + fileSize(url, fileManager: fileManager)
            }
            report.reclaimableBytes += bytes
            if dryRun { continue }

            var removedNames: [String] = []
            var removedBytes: Int64 = 0
            for audio in audioFiles {
                let size = fileSize(audio, fileManager: fileManager)
                do {
                    try fileManager.removeItem(at: audio)
                    removedNames.append(audio.lastPathComponent)
                    removedBytes += size
                    report.deletedFiles += 1
                } catch {
                    report.failures.append(
                        "\(session.lastPathComponent)/\(audio.lastPathComponent): \(error)"
                    )
                }
            }

            report.reclaimedBytes += removedBytes
            let hasRemainingAudio = audioFileNames.contains {
                fileManager.fileExists(
                    atPath: session.appendingPathComponent($0).path
                )
            }
            if !removedNames.isEmpty, !hasRemainingAudio {
                report.cleanedSessions += 1
                do {
                    try writeReceipt(
                        session: session,
                        policy: policy,
                        deletedFiles: removedNames,
                        deletedAt: now
                    )
                } catch {
                    report.failures.append(
                        "\(session.lastPathComponent)/\(receiptFileName): \(error)"
                    )
                }
            }
        }
        return report
    }

    private static func sessionEndedAt(metaURL: URL) -> Date? {
        guard
            let data = try? Data(contentsOf: metaURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let value = json["ended"] as? String
        else { return nil }

        let standard = ISO8601DateFormatter()
        if let date = standard.date(from: value) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value)
    }

    private static func googleExportSucceeded(session: URL) -> Bool {
        let url = session.appendingPathComponent(googleExportReceiptFileName)
        guard
            let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            json["status"] as? String == "exported",
            let documentID = json["document_id"] as? String,
            !documentID.isEmpty
        else { return false }
        return true
    }

    private static func fileSize(_ url: URL, fileManager: FileManager) -> Int64 {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func writeReceipt(
        session: URL,
        policy: AudioRetentionPolicy,
        deletedFiles: [String],
        deletedAt: Date
    ) throws {
        let payload: [String: Any] = [
            "version": 1,
            "audio_days": policy.audioDays,
            "audio_deleted_at": ISO8601DateFormatter().string(from: deletedAt),
            "deleted_files": deletedFiles.sorted(),
        ]
        let data = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(
            to: session.appendingPathComponent(receiptFileName),
            options: .atomic
        )
    }
}

actor AudioRetentionCoordinator {
    func cleanup(
        root: URL,
        policy: AudioRetentionPolicy,
        now: Date = Date()
    ) -> AudioRetentionReport {
        AudioRetention.cleanup(root: root, policy: policy, now: now)
    }
}
