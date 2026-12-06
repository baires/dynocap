import Foundation
import XCTest

@testable import DynoCapCore

final class EvaluationBaselineTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private var manifest: EvaluationManifest {
        EvaluationManifest(schemaVersion: 1, project: "project", candidates: [.init(name: "fix", patch: "fix.patch")],
                           command: ["sh", "test.sh"], runtime: "shell:1", deadlineSeconds: 10, concurrency: 1)
    }

    func testManifestPathsAndValidation() throws {
        let root = try fixture()
        let file = root.appendingPathComponent("eval.json")
        func read(_ manifest: EvaluationManifest) throws -> EvaluationManifest {
            try JSONEncoder().encode(manifest).write(to: file)
            return try EvaluationManifest.read(file.path)
        }
        let parsed = try read(manifest)
        XCTAssertEqual(parsed.project, root.appendingPathComponent("project").path)
        XCTAssertEqual(parsed.candidates.first?.patch, root.appendingPathComponent("fix.patch").path)
        let invalid: [(inout EvaluationManifest) -> Void] = [
            { $0.schemaVersion = 2 }, { $0.command = [] }, { $0.project = "" }, { $0.concurrency = 0 },
            { $0.deadlineSeconds = 0 }, { $0.candidates = [] }, { $0.candidates += $0.candidates },
            { $0.candidates[0].name = "../bad" }, { $0.candidates[0].patch = "" },
        ]
        for mutate in invalid {
            var input = manifest
            mutate(&input)
            XCTAssertThrowsError(try read(input))
        }
    }

    func testRecoveryKeepsPublishedCaptureAndDiscardsPartialCapture() throws {
        let root = try fixture()
        let tasks = TaskManager(paths: DynoCapPaths(home: root), arch: "aarch64", boot: { _ in throw DynoCapError("unexpected boot") },
                                execute: { _, _, _, _, _, _ in throw DynoCapError("unexpected exec") }, destroy: { _ in })
        try tasks.recover()
        var record = TaskRecord(id: "task-capture", phase: "starting", runtimeDigest: "runtime", createdAtUnix: unixNow(),
                                expiresAtUnix: unixNow() + 60, network: .none)
        let directory = tasks.dir(record.id)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let input = directory.appendingPathComponent("import.tar")
        let patch = root.appendingPathComponent("candidate.patch")
        var evaluation = manifest
        evaluation.candidates[0].patch = patch.path
        tasks.current = record
        try tasks.save(record)
        try Data("tree".utf8).write(to: input)
        XCTAssertThrowsError(try tasks.publishBaseline(evaluation, record: &record, archive: input, history: nil))
        try tasks.recover()
        XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent("evaluation.partial").path))
        XCTAssertNil(try tasks.load(record.id).evaluationBaseline)

        try Data("patch".utf8).write(to: patch)
        try Data("tree".utf8).write(to: input)
        try tasks.publishBaseline(evaluation, record: &record, archive: input, history: nil)
        tasks.stopped(record.id, reason: "teardown")
        try tasks.recover()
        let reloaded = try XCTUnwrap(tasks.load(record.id).evaluationBaseline)
        XCTAssertEqual(reloaded.workspaceSHA256, try dataDigest(Data("tree".utf8)))
        XCTAssertEqual(reloaded.patchDigests["fix"], try dataDigest(Data("patch".utf8)))
        XCTAssertTrue(fm.fileExists(atPath: reloaded.directory))
        XCTAssertEqual(try tasks.load(record.id).phase, "completed")
        record.expiresAtUnix = unixNow() - 1
        try tasks.save(record)
        tasks.sweepExpired()
        XCTAssertFalse(fm.fileExists(atPath: reloaded.directory))
    }
}
