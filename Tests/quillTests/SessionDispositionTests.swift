import Foundation
import XCTest
@testable import quill

final class SessionDispositionTests: XCTestCase {
    private let fm = FileManager.default
    private func fixture() throws -> (URL, URL) {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let dir = try RecordingSession(root: root).dir
        try Data(#"{"files":{"mic":"mic.caf"}}"#.utf8).write(to: dir.appendingPathComponent("meta.json"))
        for name in ["mic.caf", "transcript.json", "transcript.md"] {
            try Data("fixture".utf8).write(to: dir.appendingPathComponent(name))
        }
        return (root, dir)
    }

    func testInterruptedRemovalResumesWithoutReusingID() throws {
        let (root, dir) = try fixture()
        let id = dir.lastPathComponent
        let stage = dir.appendingPathComponent(".quill-artifacts-\(UUID())")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        try Data().write(to: stage.appendingPathComponent("old-speakers.json"))
        let partial = SessionDisposition.run(root: root, id: id, remove: true) { throw CocoaError(.fileWriteUnknown) }
        XCTAssertEqual(partial.outcome, "failed")
        XCTAssertEqual(SessionDisposition.run(root: root, id: id, remove: false).reason, "incomplete")
        let done = SessionDisposition.run(root: root, id: id, remove: true)
        XCTAssertEqual(done.outcome, "removed")
        XCTAssertFalse(fm.fileExists(atPath: dir.path))
        let next = try RecordingSession(root: root)
        XCTAssertNotEqual(next.dir, dir)
        let retry = SessionDisposition.run(root: root, id: id, remove: true)
        XCTAssertEqual(retry.outcome, "already_removed")
        XCTAssertEqual(retry.time, done.time)
        XCTAssertTrue(fm.fileExists(atPath: next.dir.path))
    }

    func testHoldBusyUnsafeAndUnownedFiles() throws {
        let (root, dir) = try fixture()
        func remove() -> SessionDisposition.Result { SessionDisposition.run(root: root, id: dir.lastPathComponent, remove: true) }
        try withExtendedLifetime(SessionDisposition.writer(dir)) { XCTAssertEqual(remove().reason, "busy") }
        let hold = dir.appendingPathComponent(".quill-hold")
        try Data().write(to: hold)
        XCTAssertEqual(remove().reason, "held")
        try fm.removeItem(at: hold)
        let notes = dir.appendingPathComponent("notes.md")
        try Data().write(to: notes)
        let link = dir.appendingPathComponent("speakers.json")
        try fm.createSymbolicLink(at: link, withDestinationURL: notes)
        XCTAssertEqual(remove().reason, "unsafe_target")
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("mic.caf").path))
        try fm.removeItem(at: link)
        XCTAssertEqual(remove().outcome, "removed")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["notes.md"])
        XCTAssertEqual(SessionDisposition.run(root: root, id: "missing", remove: true).outcome, "unknown")
    }
}
