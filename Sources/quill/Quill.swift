import AppKit
import ArgumentParser
import Foundation

@main
struct Quill: ParsableCommand {
    static let releaseVersion = "0.2.0"

    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        version: releaseVersion,
        subcommands: [Run.self, Doctor.self, Install.self, Rediarize.self, Retranscribe.self, Remove.self, Disposition.self, Expiry.self],
        defaultSubcommand: Run.self
    )
}

struct DispositionTarget: ParsableArguments {
    @Argument(help: "Exact recording directory name, not a path.") var sessionID: String
    @Option(help: "Override the configured recordings root.") var out: String?

    func report(remove: Bool) throws {
        let result = SessionDisposition.run(root: Config.resolveRoot(cliOverride: out), id: sessionID, remove: remove)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(result), as: UTF8.self))
        if !["removed", "already_removed"].contains(result.outcome) { throw ExitCode.failure }
    }
}

struct Remove: ParsableCommand {
    @OptionGroup var target: DispositionTarget
    @Flag(help: "Confirm removal of this specific recording.") var confirm = false
    func run() throws {
        guard confirm else { throw ValidationError("removal requires --confirm") }
        try target.report(remove: true)
    }
}

struct Disposition: ParsableCommand {
    @OptionGroup var target: DispositionTarget
    func run() throws { try target.report(remove: false) }
}

struct Expiry: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Preview recording expiry or look up a known session. Times are UTC.")
    @Argument(help: "Exact session ID; omit to preview current sessions.") var sessionID: String?
    @Option(help: "Override the configured recordings root.") var out: String?

    static func sessions(_ root: URL) throws -> [String] {
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        return try entries.filter {
            let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values.isDirectory == true && values.isSymbolicLink != true
        }.map(\.lastPathComponent).sorted()
    }

    func run() throws {
        let root = Config.resolveRoot(cliOverride: out)
        let ids = try sessionID.map { [$0] } ?? Self.sessions(root)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for id in ids {
            let result = SessionDisposition.run(root: root, id: id, remove: false, expiry: true)
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        }
    }

    static func sweep(_ root: URL) {
        guard Config.expiryDays() != nil else { return }
        do {
            for id in try sessions(root) {
                let result = SessionDisposition.run(root: root, id: id, remove: true, expiry: true)
                if result.outcome == "failed" || result.reason == "unsafe_target" {
                    FileHandle.standardError.write(Data("expiry \(id): \(result.reason)\n".utf8))
                }
            }
        } catch { FileHandle.standardError.write(Data("expiry scan failed: \(error)\n".utf8)) }
    }
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the menu-bar daemon (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    func run() throws {
        // ArgumentParser invokes run() on the main thread; promote that fact
        // to the type system so AppKit calls are cleanly isolated.
        try MainActor.assumeIsolated { try runMain() }
    }

    @MainActor
    private func runMain() throws {
        let root = Config.resolveRoot(cliOverride: out)
        RecordingsAgentsDoc.ensureUpToDate(root: root)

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

        // SIGINT (Ctrl-C) is the interactive case; SIGTERM is what
        // `launchctl`/shutdown/kill send to stop the LaunchAgent, and SIGHUP
        // fires if a controlling terminal goes away out from under a
        // manually-started process. All three used to fall through to the
        // OS default (instant termination, no cleanup) — losing a
        // recording's meta.json and orphaning its audio with no chance for
        // the transcription queue to ever pick it up. Route all three
        // through the same graceful shutdown as SIGINT.
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                FileHandle.standardError.write(Data("\nshutting down\n".utf8))
                MainActor.assumeIsolated { controller.shutdown() }
            }
            source.resume()
            signal(sig, SIG_IGN)
            signalSources.append(source)
        }

        FileHandle.standardError.write(Data(
            "quill up · recordings → \(root.path) · ^C to quit\n".utf8
        ))
        app.run()
    }
}

/// Re-runs diarization for one already-transcribed session with a known
/// speaker count, when FluidAudio's automatic detection got it wrong (most
/// visibly: a whole room of people collapsed into a single "Speaker 1" — see
/// `.issues/rca-002-diarization-speaker-collapse.md`). Overwrites
/// transcript.json/transcript.md/speakers.json for that session; the audio
/// isn't re-recorded, only re-diarized (mic and system tracks are still
/// re-transcribed, since ASR and diarization run together per track).
struct Rediarize: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rediarize",
        abstract: "Re-run diarization for one session with a known speaker count."
    )

    @Argument(help: "Path to the session folder, e.g. ~/Recordings/2026.08.05-1104.")
    var session: String

    @Option(name: .long, help: "Exact number of distinct voices on the mic track.")
    var micSpeakers: Int?

    @Option(name: .long, help: "Exact number of distinct voices on the system-audio track.")
    var systemSpeakers: Int?

    func run() throws {
        guard micSpeakers != nil || systemSpeakers != nil else {
            throw ValidationError("pass --mic-speakers and/or --system-speakers")
        }

        let dir = URL(fileURLWithPath: session).standardizedFileURL
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path) else {
            throw ValidationError("no meta.json in \(dir.path) — is this a session folder?")
        }

        var overrides: [String: Int] = [:]
        if let micSpeakers { overrides["me"] = micSpeakers }
        if let systemSpeakers { overrides["them"] = systemSpeakers }

        FileHandle.standardError.write(Data("rediarizing \(dir.lastPathComponent)…\n".utf8))

        // `quill`'s subcommand tree stays synchronous (Run.run() depends on
        // being invoked on the main thread — see its assumeIsolated comment)
        // so this bridges out to the coordinator's async API with a
        // semaphore rather than making the whole tree async.
        final class ResultBox: @unchecked Sendable {
            var error: Error?
        }
        let result = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            do {
                try await TranscriptionCoordinator().reprocess(dir, speakerCountOverrides: overrides)
            } catch {
                result.error = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let error = result.error { throw error }

        print("done — \(dir.appendingPathComponent("transcript.md").path)")
    }
}

/// Forces a full re-transcription of one session — the manual escape hatch
/// for when a transcript is missing, empty, partial, or stale, without
/// deleting transcript.json/transcript.md by hand first (the previous
/// workaround). Mic/system audio and meta.json are untouched; only the
/// generated transcript files (and speakers.json) are replaced, and only
/// after a successful pass.
struct Retranscribe: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "retranscribe",
        abstract: "Force a full re-transcription of one session."
    )

    @Argument(help: "Path to the session folder, e.g. ~/Recordings/2026.08.05-1104.")
    var session: String

    func run() throws {
        let dir = URL(fileURLWithPath: session).standardizedFileURL
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path) else {
            throw ValidationError("no meta.json in \(dir.path) — is this a session folder?")
        }

        FileHandle.standardError.write(Data("retranscribing \(dir.lastPathComponent)…\n".utf8))

        // Same synchronous-command-tree bridge as Rediarize.run() above —
        // see its comment.
        final class ResultBox: @unchecked Sendable {
            var error: Error?
        }
        let result = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            do {
                try await TranscriptionCoordinator().retranscribe(dir)
            } catch {
                result.error = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let error = result.error { throw error }

        print("done — \(dir.appendingPathComponent("transcript.md").path)")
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

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    private let root: URL
    private let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private var session: RecordingSession?
    private var ticker: Timer?
    private var watchTimer: Timer?
    private let expiryTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "quill.expiry", qos: .utility))
    private var reminderIntervalSeconds: TimeInterval = 0
    private var nextReminderAt: TimeInterval = 0

    /// How often to re-scan the recordings root for sessions this process
    /// didn't create itself — e.g. a mobile companion dropping a folder in
    /// via iCloud Drive sync. `resumePending` only runs at launch otherwise,
    /// so without this a synced-in session would sit untranscribed until the
    /// next restart.
    private static let watchIntervalSeconds: TimeInterval = 30

    init(root: URL) {
        self.root = root
        expiryTimer.setEventHandler { Expiry.sweep(root) }
        expiryTimer.schedule(deadline: .now(), repeating: .seconds(3600))
        expiryTimer.resume()
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.update(recording: false, elapsed: nil)

        Task { [transcription, root] in
            await transcription.setStatusHandler { status in
                Task { @MainActor [weak self] in
                    self?.showTranscription(status)
                }
            }
            await transcription.resumePending(root: root)
        }

        watchTimer = Timer.scheduledTimer(withTimeInterval: Self.watchIntervalSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scanForExternalSessions() }
        }
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        expiryTimer.cancel()
        watchTimer?.invalidate()
        watchTimer = nil
        stopSession()
        NSApp.terminate(nil)
    }

    private func scanForExternalSessions() {
        Task { [transcription, root] in await transcription.resumePending(root: root) }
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
            notifyUser(title: "quill — recording failed", body: "\(error)")
            return
        }

        menuBar.update(recording: true, elapsed: "0:00")
        let reminderMinutes = Config.reminderIntervalMinutes()
        reminderIntervalSeconds = reminderMinutes > 0 ? TimeInterval(reminderMinutes * 60) : 0
        nextReminderAt = reminderIntervalSeconds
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

        let dir = session.dir
        Task { [transcription] in await transcription.enqueue(dir) }
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? "transcribing \(name) · \(queued) queued" : "transcribing \(name)"
            )
        case .failed(let name):
            menuBar.updateTranscription("transcription failed · \(name)")
        }
    }

    private func tick() {
        guard let session else { return }
        let elapsed = Date().timeIntervalSince(session.startedAt)
        menuBar.update(recording: true, elapsed: Self.format(elapsed))

        // Nothing else interrupts a long-forgotten recording, so nudge the
        // user periodically instead of relying on them to notice the menu
        // bar. reminderIntervalSeconds is 0 when disabled via config.
        if reminderIntervalSeconds > 0, elapsed >= nextReminderAt {
            FileHandle.standardError.write(Data("reminder · still recording · \(Self.format(elapsed))\n".utf8))
            notifyUser(title: "quill — still recording", body: "still recording · \(Self.format(elapsed))")
            nextReminderAt += reminderIntervalSeconds
        }
    }

    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
