import Foundation

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic input and Mac playback) plus a meta.json written on clean stop. Tracks
/// are separate audio sources, not verified speaker identities: several people
/// can share a mic, and Mac playback can bleed into it.
final class RecordingSession {
    let dir: URL
    private var captureLock: SessionLock?
    let startedAt = Date()

    private let mic = MicRecorder()
    private let system = SystemAudioRecorder()

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (yyyy.MM.dd-HHmm, suffixed on
    /// collision) without starting capture yet.
    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let allocation = try SessionLock(root, wait: true)
        defer { withExtendedLifetime(allocation) {} }
        let base = Self.folderFormat.string(from: startedAt)
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while try FileManager.default.fileExists(atPath: candidate.path) || SessionDisposition.reserved(candidate) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
        captureLock = try SessionLock(candidate)
        dir = candidate
    }

    /// Start both tracks. If the mic fails after the system tap started, the
    /// tap is torn down so we never run half a session silently.
    func start() throws {
        try system.start(writingTo: dir.appendingPathComponent("system.caf"))
        do {
            try mic.start(writingTo: dir.appendingPathComponent("mic.caf"))
        } catch {
            system.stop()
            throw error
        }
    }

    /// Stop both tracks and write meta.json.
    func stop() {
        defer { captureLock = nil }
        mic.stop()
        system.stop()

        let ended = Date()
        let iso = ISO8601DateFormatter()

        // The tracks don't start on the same buffer; record how far each
        // lags the earliest so transcript timestamps share one clock.
        let micStart = mic.firstBufferAt ?? startedAt
        let systemStart = system.firstBufferAt ?? startedAt
        let earliest = min(micStart, systemStart)

        let meta: [String: Any] = [
            "started": iso.string(from: startedAt),
            "ended": iso.string(from: ended),
            "duration_seconds": Int(ended.timeIntervalSince(startedAt)),
            "files": ["mic": "mic.caf", "system": "system.caf"],
            "start_offset_ms": [
                "mic": Int(micStart.timeIntervalSince(earliest) * 1000),
                "system": Int(systemStart.timeIntervalSince(earliest) * 1000),
            ],
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: meta,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            do {
                try data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
                if let days = Config.expiryDays() {
                    try SessionDisposition.enroll(dir, expiresAt: ended.addingTimeInterval(Double(days) * 86_400))
                }
            } catch {
                FileHandle.standardError.write(Data("could not finalize recording metadata: \(error)\n".utf8))
            }
        }
    }
}
