import Foundation
import XCTest

@testable import quill

final class AudioRetentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testDeletesExpiredAudioAfterTranscriptAndWritesReceipt() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(root: root, ageDays: 8, transcript: true)

        let report = AudioRetention.cleanup(
            root: root,
            policy: policy(),
            now: now
        )

        XCTAssertEqual(report.cleanedSessions, 1)
        XCTAssertEqual(report.eligibleFiles, 2)
        XCTAssertEqual(report.deletedFiles, 2)
        XCTAssertFalse(exists(session, "mic.caf"))
        XCTAssertFalse(exists(session, "system.caf"))
        XCTAssertTrue(exists(session, "transcript.json"))
        XCTAssertTrue(exists(session, "meta.json"))
        XCTAssertTrue(exists(session, AudioRetention.receiptFileName))
    }

    func testKeepsAudioBeforeExpiry() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(root: root, ageDays: 6, transcript: true)

        let report = AudioRetention.cleanup(
            root: root,
            policy: policy(),
            now: now
        )

        XCTAssertEqual(report.eligibleSessions, 0)
        XCTAssertTrue(exists(session, "mic.caf"))
        XCTAssertTrue(exists(session, "system.caf"))
    }

    func testWaitsForTranscript() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(root: root, ageDays: 8, transcript: false)

        let report = AudioRetention.cleanup(
            root: root,
            policy: policy(),
            now: now
        )

        XCTAssertEqual(report.waitingForTranscript, 1)
        XCTAssertTrue(exists(session, "mic.caf"))
        XCTAssertTrue(exists(session, "system.caf"))
    }

    func testDryRunDoesNotDeleteOrWriteReceipt() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(root: root, ageDays: 8, transcript: true)

        let report = AudioRetention.cleanup(
            root: root,
            policy: policy(),
            now: now,
            dryRun: true
        )

        XCTAssertEqual(report.eligibleSessions, 1)
        XCTAssertEqual(report.deletedFiles, 0)
        XCTAssertGreaterThan(report.reclaimableBytes, 0)
        XCTAssertTrue(exists(session, "mic.caf"))
        XCTAssertTrue(exists(session, "system.caf"))
        XCTAssertFalse(exists(session, AudioRetention.receiptFileName))
    }

    func testGoogleExportRequirementUsesSuccessfulReceipt() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(root: root, ageDays: 8, transcript: true)
        let strict = AudioRetentionPolicy(
            audioDays: 7,
            requireTranscript: true,
            requireGoogleExport: true
        )

        var report = AudioRetention.cleanup(root: root, policy: strict, now: now)
        XCTAssertEqual(report.waitingForGoogleExport, 1)
        XCTAssertTrue(exists(session, "mic.caf"))

        let receipt: [String: Any] = [
            "status": "exported",
            "document_id": "doc-123",
        ]
        let data = try JSONSerialization.data(withJSONObject: receipt)
        try data.write(
            to: session.appendingPathComponent(AudioRetention.googleExportReceiptFileName)
        )

        report = AudioRetention.cleanup(root: root, policy: strict, now: now)
        XCTAssertEqual(report.cleanedSessions, 1)
        XCTAssertFalse(exists(session, "mic.caf"))
        XCTAssertFalse(exists(session, "system.caf"))
    }

    private func policy() -> AudioRetentionPolicy {
        AudioRetentionPolicy(
            audioDays: 7,
            requireTranscript: true,
            requireGoogleExport: false
        )
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-retention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeSession(
        root: URL,
        ageDays: Int,
        transcript: Bool
    ) throws -> URL {
        let session = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let ended = now.addingTimeInterval(-TimeInterval(ageDays) * 24 * 60 * 60)
        let meta: [String: Any] = [
            "started": ISO8601DateFormatter().string(
                from: ended.addingTimeInterval(-60)
            ),
            "ended": ISO8601DateFormatter().string(from: ended),
            "duration_seconds": 60,
        ]
        try JSONSerialization.data(withJSONObject: meta)
            .write(to: session.appendingPathComponent("meta.json"))
        try Data(repeating: 1, count: 128)
            .write(to: session.appendingPathComponent("mic.caf"))
        try Data(repeating: 2, count: 256)
            .write(to: session.appendingPathComponent("system.caf"))
        if transcript {
            try Data("{}".utf8)
                .write(to: session.appendingPathComponent("transcript.json"))
        }
        return session
    }

    private func exists(_ session: URL, _ name: String) -> Bool {
        FileManager.default.fileExists(
            atPath: session.appendingPathComponent(name).path
        )
    }
}
