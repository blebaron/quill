import Darwin
import Foundation

private enum DispositionError: Error { case busy, unsafe, filesystem }

/// File descriptors pin directories while cooperating Quill processes act on them.
final class SessionLock {
    let fd: Int32
    init(_ url: URL, wait: Bool = false) throws {
        fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DispositionError.filesystem }
        guard flock(fd, LOCK_EX | (wait ? 0 : LOCK_NB)) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? DispositionError.busy : DispositionError.filesystem
        }
    }
    deinit { close(fd) }
}

enum SessionDisposition {
    struct Result: Codable {
        let sessionID: String
        let outcome: String
        let reason: String
        let time: Date
        var expiresAt: Date?
    }
    private struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let birthSeconds: Int
        let birthNanos: Int
        init(_ s: stat) {
            device = s.st_dev; inode = s.st_ino
            birthSeconds = s.st_birthtimespec.tv_sec; birthNanos = s.st_birthtimespec.tv_nsec
        }
    }
    private struct Journal: Codable {
        let directory: Identity
        let files: [String: Identity]
        var finished: Date?
        var cause: String?
    }
    private struct Enrollment: Codable {
        let version: Int
        let directory: Identity
        let expiresAt: Date
    }
    private static func enrollmentURL(_ dir: URL) throws -> URL {
        let state = dir.deletingLastPathComponent().appendingPathComponent(".quill-expiry")
        if let s = try info(state), type(s) != S_IFDIR { throw DispositionError.unsafe }
        return state.appendingPathComponent(dir.lastPathComponent)
    }
    static func enroll(_ dir: URL, expiresAt: Date) throws {
        let url = try enrollmentURL(dir)
        guard let s = try info(dir), type(s) == S_IFDIR else { throw DispositionError.unsafe }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enrollment = Enrollment(version: 1, directory: Identity(s), expiresAt: expiresAt)
        try JSONEncoder().encode(enrollment).write(to: url, options: .atomic)
    }
    static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 240 &&
            !name.contains("/") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    private static func info(_ url: URL) throws -> stat? {
        var s = stat()
        if lstat(url.path, &s) == 0 { return s }
        if errno == ENOENT { return nil }
        throw DispositionError.filesystem
    }
    private static func type(_ s: stat) -> mode_t { s.st_mode & S_IFMT }
    private static func journalURL(_ dir: URL) throws -> URL {
        let state = dir.deletingLastPathComponent().appendingPathComponent(".quill-dispositions")
        if let s = try info(state), type(s) != S_IFDIR { throw DispositionError.unsafe }
        return state.appendingPathComponent(dir.lastPathComponent)
    }
    static func reserved(_ dir: URL) throws -> Bool { try info(journalURL(dir)) != nil }

    static func writer(_ dir: URL) throws -> SessionLock {
        let lock = try SessionLock(dir)
        guard try !reserved(dir) else { throw DispositionError.busy }
        return lock
    }

    static func run(root: URL, id: String, remove: Bool, expiry: Bool = false, now: Date = Date(),
                    afterUnlink: () throws -> Void = {}, enabled: () -> Bool = { Config.expiryDays() != nil }) -> Result {
        var expiresAt: Date?
        func result(_ outcome: String, _ reason: String, _ time: Date = Date()) -> Result {
            Result(sessionID: id, outcome: outcome, reason: reason, time: time, expiresAt: expiresAt)
        }
        guard valid(id) else { return result("blocked", "invalid_id") }
        do {
            let rootLock = try SessionLock(root, wait: true)
            defer { withExtendedLifetime(rootLock) {} }
            let dir = root.appendingPathComponent(id)
            let receipt = try journalURL(dir)
            var journal: Journal?
            if let s = try info(receipt) {
                guard type(s) == S_IFREG else { throw DispositionError.unsafe }
                journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: receipt))
            }
            if let finished = journal?.finished {
                if let entry = try info(dir), journal?.directory != Identity(entry) {
                    return result("unknown", "directory_changed")
                }
                return result(remove ? "already_removed" : "removed", journal?.cause ?? "explicit", finished)
            }
            let entry = try info(dir)
            if !remove && (!expiry || journal != nil) { return result(journal != nil ? "failed" : "unknown", journal != nil ? "incomplete" : "no_receipt") }
            guard let entry else { return result(journal == nil ? "unknown" : "failed", "missing_directory") }
            guard type(entry) == S_IFDIR else { throw DispositionError.unsafe }
            let lock = try SessionLock(dir)
            defer { withExtendedLifetime(lock) {} }
            if expiry {
                let url = try enrollmentURL(dir)
                guard let s = try info(url) else { return result("excluded", "not_enrolled") }
                guard type(s) == S_IFREG else { throw DispositionError.unsafe }
                let enrollment = try JSONDecoder().decode(Enrollment.self, from: Data(contentsOf: url))
                guard enrollment.version == 1, enrollment.directory == Identity(entry) else { return result("excluded", "enrollment_mismatch") }
                expiresAt = enrollment.expiresAt
                if let journal, journal.cause != "age" { return result("blocked", "explicit_removal_incomplete") }
                guard enabled() else { return result("paused", "disabled") }
            }
            guard try info(dir.appendingPathComponent(".quill-hold")) == nil else { return result("blocked", "held") }
            if let expiresAt, now < expiresAt { return result("pending", "before_expiry") }
            if journal == nil {
                for name in expiry ? ["meta.json"] : ["meta.json", "transcript.json"] {
                    guard let s = try info(dir.appendingPathComponent(name)) else { return result("blocked", "not_completed") }
                    guard type(s) == S_IFREG else { throw DispositionError.unsafe }
                }
                let files = try inventory(dir)
                if !remove { return result("eligible", "age") }
                let initial = Journal(directory: Identity(entry), files: files, cause: expiry ? "age" : "explicit")
                try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(initial).write(to: receipt, options: .atomic)
                journal = initial
            }
            guard let record = journal, record.directory == Identity(entry) else { return result("failed", "directory_changed") }
            // A journal is disk input, including after an interrupted attempt.
            // Only a known staging directory may be a parent of a member.
            var parents: [String: SessionLock] = [:]
            for name in record.files.keys {
                let parts = name.components(separatedBy: "/")
                if parts.count == 1, valid(name) || isStage(name) { continue }
                guard parts.count == 2, isStage(parts[0]), stageMembers.contains(parts[1]),
                      record.files[parts[0]] != nil else { throw DispositionError.unsafe }
                if parents[parts[0]] == nil, let s = try info(dir.appendingPathComponent(parts[0])) {
                    guard type(s) == S_IFDIR, Identity(s) == record.files[parts[0]] else { throw DispositionError.unsafe }
                    parents[parts[0]] = try SessionLock(dir.appendingPathComponent(parts[0]))
                }
            }
            // Validate every surviving member before resuming a partial removal.
            for (name, expected) in record.files {
                let url = dir.appendingPathComponent(name)
                if let s = try info(url), Identity(s) != expected { return result("failed", "member_changed") }
            }
            for name in record.files.keys.sorted(by: >) {
                let url = dir.appendingPathComponent(name)
                guard let s = try info(url) else { continue }
                guard Identity(s) == record.files[name] else { return result("failed", "member_changed") }
                let parts = name.components(separatedBy: "/")
                let parent = parts.count == 1 ? lock : parents[parts[0]]
                guard let parent, let leaf = parts.last else { throw DispositionError.unsafe }
                let rc = unlinkat(parent.fd, leaf, type(s) == S_IFDIR ? AT_REMOVEDIR : 0)
                guard rc == 0 else { throw DispositionError.filesystem }
                try afterUnlink()
            }
            for name in record.files.keys where try info(dir.appendingPathComponent(name)) != nil { throw DispositionError.filesystem }
            let now = Date()
            let completed = Journal(directory: record.directory, files: [:], finished: now, cause: record.cause)
            try JSONEncoder().encode(completed).write(to: receipt, options: .atomic)
            // Directory cleanup is optional; unrelated contents always survive.
            _ = rmdir(dir.path)
            return result("removed", record.cause ?? "explicit", now)
        } catch DispositionError.busy { return result("blocked", "busy") }
        catch DispositionError.unsafe { return result("blocked", "unsafe_target") }
        catch { return result("failed", "filesystem_or_format_error") }
    }

    private static let artifacts = ["transcript.json", "transcript.md", "speakers.json"]
    private static let stageMembers = Set(artifacts + artifacts.map { "old-" + $0 })
    private static func isStage(_ name: String) -> Bool {
        let prefix = ".quill-artifacts-"
        return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }

    private static func inventory(_ dir: URL) throws -> [String: Identity] {
        var names = artifacts + ["meta.json", "transcribe.log"]
        let tracks = try SessionMeta.read(from: dir).tracks
        guard !tracks.isEmpty else { throw DispositionError.unsafe }
        for track in tracks {
            guard valid(track.file), ["caf", "wav", "m4a", "mp3", "aiff", "aac", "flac"].contains((track.file as NSString).pathExtension.lowercased()) else { throw DispositionError.unsafe }
            names.append(track.file)
        }
        var files: [String: Identity] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where isStage(name) {
            let stage = dir.appendingPathComponent(name)
            guard let s = try info(stage), type(s) == S_IFDIR else { throw DispositionError.unsafe }
            let members = try FileManager.default.contentsOfDirectory(atPath: stage.path)
            guard members.allSatisfy(stageMembers.contains) else { throw DispositionError.unsafe }
            files[name] = Identity(s)
            names += members.map { name + "/" + $0 }
        }
        for name in names {
            if let s = try info(dir.appendingPathComponent(name)) {
                guard type(s) == S_IFREG else { throw DispositionError.unsafe }
                files[name] = Identity(s)
            }
        }
        return files
    }
}
