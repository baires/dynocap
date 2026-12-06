import Foundation
import XCTest

@testable import DynoCapCore

final class CandidateComparisonTests: XCTestCase {
    private let fm = FileManager.default

    private func manager() throws -> TaskManager {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let tasks = TaskManager(
            paths: DynoCapPaths(home: root), arch: "aarch64",
            boot: { request in
                VMRecord(
                    name: request.name, phase: .running, cpus: request.cpus, memoryMB: request.memoryMB, daemonToken: "token",
                    createdAtUnix: request.createdAtUnix ?? unixNow(), ttlSeconds: request.ttlSeconds, message: nil, network: request.network)
            },
            execute: { _, _, _, _, _, _ in Data() },
            destroy: { _ in },
            hostTree: { _, _, _, _ in Data() })
        try tasks.recover()
        return tasks
    }

    private func plant(
        _ tasks: TaskManager, name: String, outcome: String, patch: String, applied: Bool, exitCode: Int32 = 0, expiresAtUnix: Int64? = nil
    ) throws -> CandidateResult {
        let id = "task-" + name
        let directory = tasks.dir(id)
        let resultDir = directory.appendingPathComponent("result")
        try fm.createDirectory(at: resultDir, withIntermediateDirectories: true)
        let bytes = Data(patch.utf8)
        try bytes.write(to: resultDir.appendingPathComponent("candidate.patch"))
        let now = unixNow()
        let deadline = expiresAtUnix ?? now + 7 * 86400
        let result = CandidateResult(
            schemaVersion: 1, id: id, baseline: "task-baseline", name: name, patchDigest: try dataDigest(bytes), runtime: "shell:1",
            command: ["sh", "test.sh"], outcome: outcome, exitCode: exitCode, patchApplied: applied, durationMS: 12,
            sensitivePaths: sensitivePatchFindings(patch), logs: CandidateLogs(patch: nil, verification: nil), resultDirectory: resultDir.path,
            expiresAtUnix: deadline, workspaceMode: "archive", message: nil)
        try JSONEncoder().encode(result).write(to: resultDir.appendingPathComponent("result.json"))
        let baseline = try tasks.load("task-baseline")
        let record = TaskRecord(
            id: id, name: name, releasedName: nil, runtimes: nil, phase: outcome == "passed" ? "completed" : "failed",
            runtimeDigest: baseline.runtimeDigest, createdAtUnix: now, expiresAtUnix: deadline, resultDirectory: resultDir.path,
            sourcePath: nil, sourceUrl: nil, sourceRevision: nil, network: .none, evaluationBaseline: nil)
        try tasks.save(record)
        return result
    }

    private func baseline(_ tasks: TaskManager) throws {
        let record = TaskRecord(
            id: "task-baseline", name: nil, releasedName: nil, runtimes: nil, phase: "completed", runtimeDigest: "runtime-digest",
            createdAtUnix: unixNow(), expiresAtUnix: unixNow() + 7 * 86400, resultDirectory: nil, sourcePath: nil, sourceUrl: nil,
            sourceRevision: nil, network: .none, evaluationBaseline: nil)
        try fm.createDirectory(at: tasks.dir(record.id), withIntermediateDirectories: true)
        try tasks.save(record)
    }

    func testSensitivePatchFindingsFlagCIAndExecutableChangesButNotDeletions() {
        let patch = """
        diff --git a/.envrc b/.envrc
        --- a/.envrc
        +++ b/.envrc
        @@ -1 +1 @@
        -old
        +new
        diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
        deleted file mode 100644
        diff --git a/bin/tool b/bin/tool
        new file mode 100755
        --- /dev/null
        +++ b/bin/tool
        @@ -0,0 +1 @@
        +#!/bin/sh
        diff --git a/NOTES.md b/NOTES.md
        --- a/NOTES.md
        +++ b/NOTES.md
        @@ -1 +1 @@
        -a
        +b

        """
        XCTAssertEqual(sensitivePatchFindings(patch), [
            SensitiveChange(path: ".envrc", kind: "modified", reason: "direnv runs it on cd"),
            SensitiveChange(path: "bin/tool", kind: "added", reason: "becomes executable"),
        ])
    }

    func testCompareShowsOutcomesAndExportsOnlyTheSelectedPatch() throws {
        let tasks = try manager()
        try baseline(tasks)
        let riskyPatch = """
        diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
        new file mode 100644
        --- /dev/null
        +++ b/.github/workflows/ci.yml
        @@ -0,0 +1 @@
        +name: ci

        """
        let good = try plant(tasks, name: "good", outcome: "passed", patch: "good-patch\n", applied: true)
        let bad = try plant(tasks, name: "bad", outcome: "check_failed", patch: "bad-patch\n", applied: true, exitCode: 3)
        let risky = try plant(tasks, name: "risky", outcome: "passed", patch: riskyPatch, applied: true)
        let rejected = try plant(tasks, name: "rejected", outcome: "patch_rejected", patch: "nope\n", applied: false, exitCode: 1)
        let checkout = tasks.dir(good.id).deletingLastPathComponent().appendingPathComponent("checkout.txt")
        try Data("untouched".utf8).write(to: checkout)

        let comparison = try tasks.compareCandidates(["good", "bad", "risky"], select: nil)
        XCTAssertEqual(comparison.schemaVersion, 1)
        XCTAssertNil(comparison.export)
        XCTAssertEqual(comparison.candidates.map(\.outcome), ["passed", "check_failed", "passed"])
        XCTAssertEqual(comparison.candidates.map(\.exitCode), [0, 3, 0])
        XCTAssertEqual(comparison.candidates[2].sensitivePaths.map(\.path), [".github/workflows/ci.yml"])
        let shown = try formatCandidateComparison(comparison, output: .human)
        XCTAssertTrue(shown.contains("good") && shown.contains("check_failed") && shown.contains(".github/workflows/ci.yml"))

        let selected = try tasks.compareCandidates(["good", "bad", "risky"], select: "good")
        let export = try XCTUnwrap(selected.export)
        XCTAssertEqual(export.hostCheckout, "unchanged")
        XCTAssertEqual(export.patchDigest, good.patchDigest)
        XCTAssertEqual(export.outcome, "passed")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: export.patch)), Data("good-patch\n".utf8))
        XCTAssertTrue(export.applyCommand.contains(export.patch))
        XCTAssertFalse(fm.fileExists(atPath: URL(fileURLWithPath: bad.resultDirectory).appendingPathComponent("changes.patch").path))
        XCTAssertFalse(fm.fileExists(atPath: URL(fileURLWithPath: risky.resultDirectory).appendingPathComponent("changes.patch").path))
        XCTAssertEqual(try Data(contentsOf: checkout), Data("untouched".utf8))

        let partial = URL(fileURLWithPath: good.resultDirectory).appendingPathComponent("export.partial")
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        try Data("interrupted".utf8).write(to: partial.appendingPathComponent("changes.patch"))
        try fm.removeItem(at: URL(fileURLWithPath: export.patch))
        let retried = try tasks.compareCandidates(["good"], select: "good")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(retried.export).patch)), Data("good-patch\n".utf8))
        XCTAssertFalse(fm.fileExists(atPath: partial.path))

        XCTAssertThrowsError(try tasks.compareCandidates(["rejected"], select: "rejected")) { error in
            XCTAssertTrue(String(describing: error).contains("no verified patch"))
        }
        _ = rejected
    }

    func testExpiredCandidateReturnsARetentionError() throws {
        let tasks = try manager()
        try baseline(tasks)
        let result = try plant(tasks, name: "old", outcome: "passed", patch: "old\n", applied: true, expiresAtUnix: unixNow() - 5)
        XCTAssertThrowsError(try tasks.compareCandidates([result.name], select: "old")) { error in
            let failure = error as? DynoCapError
            XCTAssertEqual(failure?.code, .notFound)
            XCTAssertEqual(failure?.message, "candidate result retention expired: old")
        }
        XCTAssertTrue(fm.fileExists(atPath: result.resultDirectory))
        XCTAssertThrowsError(try tasks.compareCandidates(["missing"], select: nil)) { error in
            XCTAssertEqual((error as? DynoCapError)?.message, "candidate result not found: missing")
        }
    }

    func testCompareParsingRequiresNamesAndAListedSelection() throws {
        guard case .compare(let command) = try parseCommand(["dynocap", "compare", "good", "bad", "--select", "good", "--json"]).command else {
            return XCTFail("expected compare")
        }
        XCTAssertEqual(command.op, "compare")
        XCTAssertEqual(command.argv, ["good", "bad"])
        XCTAssertEqual(command.name, "good")
        XCTAssertEqual(try parseCommand(["dynocap", "compare", "good", "bad", "--select", "good", "--json"]).output, .json)
        XCTAssertThrowsError(try parseCommand(["dynocap", "compare"])) { error in
            XCTAssertEqual((error as? DynoCapError)?.exitCode, 2)
        }
        XCTAssertThrowsError(try parseCommand(["dynocap", "compare", "good", "--select", "other"])) { error in
            XCTAssertEqual((error as? DynoCapError)?.exitCode, 2)
        }
    }
}
