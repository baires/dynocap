import Foundation
import XCTest

@testable import DynoCapCore

final class CandidateResultTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func prepare(
        boot: ((RunRequest) throws -> VMRecord)? = nil,
        destroy: ((String) -> Void)? = nil,
        patch: Data = Data("patch-bytes".utf8)
    ) throws -> (TaskManager, String) {
        let root = try fixture()
        let disk = Data("runtime-disk".utf8)
        let digest = try dataDigest(disk)
        let runtimeDir = root.appendingPathComponent("runtimes").appendingPathComponent(digest)
        try fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        try disk.write(to: runtimeDir.appendingPathComponent("runtime.ext4"))
        try Data("kernel".utf8).write(to: runtimeDir.appendingPathComponent("kernel"))
        try Data("initrd".utf8).write(to: runtimeDir.appendingPathComponent("initrd"))
        let artifact = RuntimeArtifact(
            runtimes: [RuntimeSelection(name: "shell", version: "1")], arch: "aarch64", baseImageDigest: "base",
            artifactDigest: digest, tools: [:], environment: [:], formatVersion: RuntimeArtifact.currentFormatVersion,
            verificationCommand: ["true"])
        try JSONEncoder().encode(artifact).write(to: runtimeDir.appendingPathComponent("runtime.json"))

        var tasks: TaskManager!
        tasks = TaskManager(
            paths: DynoCapPaths(home: root), arch: "aarch64",
            boot: boot ?? { request in
                VMRecord(
                    name: request.name, phase: .running, cpus: request.cpus, memoryMB: request.memoryMB, daemonToken: "token",
                    createdAtUnix: request.createdAtUnix ?? unixNow(), ttlSeconds: request.ttlSeconds, message: nil, network: request.network)
            },
            execute: { _, _, _, _, _, _ in Data() },
            destroy: { id in
                let published = tasks.dir(id).appendingPathComponent("result/result.json")
                if !FileManager.default.fileExists(atPath: published.path) {
                    throw DynoCapError("result was not published before teardown")
                }
                destroy?(id)
            },
            hostTree: { tool, args, _, _ in
                if tool == "dynocap-mkruntime", let path = args.last {
                    FileManager.default.createFile(atPath: path, contents: Data("disk".utf8))
                }
                return Data()
            })
        try tasks.recover()
        var record = TaskRecord(
            id: "task-baseline", phase: "starting", runtimeDigest: digest, createdAtUnix: unixNow(),
            expiresAtUnix: unixNow() + 7 * 86400, network: .none)
        let directory = tasks.dir(record.id)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try tasks.save(record)
        tasks.current = record
        let archive = directory.appendingPathComponent("import.tar")
        try Data("tree-bytes".utf8).write(to: archive)
        let patchFile = root.appendingPathComponent("fix.patch")
        try patch.write(to: patchFile)
        let evaluation = EvaluationManifest(
            schemaVersion: 1, project: "project", candidates: [.init(name: "fix", patch: patchFile.path)],
            command: ["sh", "test.sh"], runtime: "shell:1", deadlineSeconds: 10, concurrency: 1)
        try tasks.publishBaseline(evaluation, record: &record, archive: archive, history: nil)
        return (tasks, record.id)
    }

    private func stored(_ result: CandidateResult) throws -> CandidateResult {
        let file = URL(fileURLWithPath: result.resultDirectory).appendingPathComponent("result.json")
        return try JSONDecoder().decode(CandidateResult.self, from: Data(contentsOf: file))
    }

    func testPassingResultIsPublishedBeforeTeardownAndKeptOnTheCreationClock() throws {
        var sawPublishedResult = false
        let (tasks, baseline) = try prepare(destroy: { _ in sawPublishedResult = true })
        let result = try tasks.fork(baseline, name: "fix", cancellation: CreationCancellation()) { _, argv, _, output, _ in
            if argv.first == "git" {
                try Data("applied".utf8).write(to: try XCTUnwrap(output))
                return 0
            }
            try Data("ok\n".utf8).write(to: try XCTUnwrap(output))
            return 0
        }
        XCTAssertTrue(sawPublishedResult)
        XCTAssertEqual(result.schemaVersion, 1)
        XCTAssertEqual(result.outcome, "passed")
        XCTAssertEqual(result.baseline, baseline)
        XCTAssertEqual(result.name, "fix")
        XCTAssertEqual(result.runtime, "shell:1")
        XCTAssertEqual(result.command, ["sh", "test.sh"])
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertNil(result.message)
        XCTAssertGreaterThanOrEqual(result.durationMS, 0)
        XCTAssertEqual(result.patchDigest, try dataDigest(Data("patch-bytes".utf8)))
        XCTAssertTrue(result.patchApplied)
        XCTAssertEqual(result.sensitivePaths, [])
        let retained = URL(fileURLWithPath: result.resultDirectory).appendingPathComponent("candidate.patch")
        XCTAssertEqual(try Data(contentsOf: retained), Data("patch-bytes".utf8))
        XCTAssertEqual(try stored(result), result)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: try XCTUnwrap(result.logs.verification)), encoding: .utf8), "ok\n")
        let record = try tasks.load(result.id)
        XCTAssertEqual(record.phase, "completed")
        XCTAssertEqual(record.resultDirectory, result.resultDirectory)
        XCTAssertEqual(result.expiresAtUnix, record.createdAtUnix + 7 * 86400)
        XCTAssertFalse(fm.fileExists(atPath: tasks.dir(result.id).appendingPathComponent("workspace.ext4").path))
        var expired = record
        expired.expiresAtUnix = unixNow() - 1
        try tasks.save(expired)
        tasks.sweepExpired()
        XCTAssertFalse(fm.fileExists(atPath: result.resultDirectory))
        XCTAssertTrue(fm.fileExists(atPath: tasks.dir(baseline).path))
    }

    func testFailingCheckStaysDistinctFromARejectedPatch() throws {
        let (failed, failedBaseline) = try prepare()
        let failure = try failed.fork(failedBaseline, name: "fix", cancellation: CreationCancellation()) { _, argv, _, output, _ in
            if argv.first == "git" { return 0 }
            try Data("nope".utf8).write(to: try XCTUnwrap(output))
            return 3
        }
        XCTAssertEqual(failure.outcome, "check_failed")
        XCTAssertEqual(failure.exitCode, 3)
        XCTAssertNil(failure.message)
        XCTAssertEqual(try failed.load(failure.id).phase, "failed")
        XCTAssertNotNil(failure.logs.verification)

        let (rejected, rejectedBaseline) = try prepare()
        let rejection = try rejected.fork(rejectedBaseline, name: "fix", cancellation: CreationCancellation()) { _, argv, _, output, _ in
            XCTAssertEqual(argv.first, "git")
            try Data("rejected".utf8).write(to: try XCTUnwrap(output))
            return 1
        }
        XCTAssertEqual(rejection.outcome, "patch_rejected")
        XCTAssertEqual(rejection.exitCode, 1)
        XCTAssertNil(rejection.logs.verification)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: try XCTUnwrap(rejection.logs.patch)), encoding: .utf8), "rejected")
        XCTAssertNotEqual(failure.outcome, rejection.outcome)
    }

    func testTimeoutStaysDistinctFromInfrastructureFailure() throws {
        let (timed, timedBaseline) = try prepare()
        let timeout = try timed.fork(timedBaseline, name: "fix", cancellation: CreationCancellation()) { _, argv, _, output, _ in
            if argv.first == "git" { return 0 }
            try Data("partial".utf8).write(to: try XCTUnwrap(output))
            return 124
        }
        XCTAssertEqual(timeout.outcome, "timeout")
        XCTAssertEqual(timeout.exitCode, 124)
        XCTAssertNil(timeout.message)

        let (thrown, thrownBaseline) = try prepare()
        let thrownTimeout = try thrown.fork(thrownBaseline, name: "fix", cancellation: CreationCancellation()) { _, argv, _, _, _ in
            if argv.first == "git" { return 0 }
            throw DynoCapError("internal command timed out")
        }
        XCTAssertEqual(thrownTimeout.outcome, "timeout")
        XCTAssertEqual(thrownTimeout.exitCode, 124)
        XCTAssertEqual(thrownTimeout.message, "internal command timed out")

        let (broken, brokenBaseline) = try prepare(boot: { _ in throw DynoCapError("guest did not boot") })
        let infrastructure = try broken.fork(brokenBaseline, name: "fix", cancellation: CreationCancellation()) { _, _, _, _, _ in
            XCTFail("check ran after boot failure")
            return 1
        }
        XCTAssertEqual(infrastructure.outcome, "infrastructure_failure")
        XCTAssertNil(infrastructure.exitCode)
        XCTAssertEqual(infrastructure.message, "guest did not boot")
        XCTAssertNil(infrastructure.logs.patch)
        XCTAssertNil(infrastructure.logs.verification)
        XCTAssertEqual(try stored(infrastructure).outcome, "infrastructure_failure")
        XCTAssertNotEqual(timeout.outcome, infrastructure.outcome)
    }

    func testDigestMismatchIsInfrastructureFailureRatherThanACheckFailure() throws {
        let (tasks, baseline) = try prepare()
        let archive = tasks.dir(baseline).appendingPathComponent("evaluation/workspace.tar")
        try Data("changed".utf8).write(to: archive)
        let result = try tasks.fork(baseline, name: "fix", cancellation: CreationCancellation()) { _, _, _, _, _ in
            XCTFail("check ran after a digest mismatch")
            return 1
        }
        XCTAssertEqual(result.outcome, "infrastructure_failure")
        XCTAssertNil(result.exitCode)
        XCTAssertTrue(result.message?.contains("digest") == true)
        XCTAssertNil(result.workspaceMode)
        XCTAssertEqual(try tasks.load(result.id).phase, "failed")
        XCTAssertFalse(result.patchApplied)
    }

    func testSensitivePathsComeFromTheRetainedPatch() throws {
        let body = """
        diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
        new file mode 100644
        --- /dev/null
        +++ b/.github/workflows/ci.yml
        @@ -0,0 +1 @@
        +name: ci

        """
        let (tasks, baseline) = try prepare(patch: Data(body.utf8))
        let result = try tasks.fork(baseline, name: "fix", cancellation: CreationCancellation()) { _, argv, _, output, _ in
            if argv.first == "git" { return 0 }
            try Data("ok\n".utf8).write(to: try XCTUnwrap(output))
            return 0
        }
        XCTAssertTrue(result.patchApplied)
        XCTAssertEqual(result.sensitivePaths, [
            SensitiveChange(path: ".github/workflows/ci.yml", kind: "added", reason: "CI workflows and actions run with repository secrets"),
        ])
    }

    func testCancellationDoesNotPublishAResult() throws {
        let cancellation = CreationCancellation()
        let (tasks, baseline) = try prepare()
        XCTAssertThrowsError(try tasks.fork(baseline, name: "fix", cancellation: cancellation) { _, argv, _, _, _ in
            if argv.first == "git" { return 0 }
            cancellation.cancel()
            throw DynoCapError("sandbox is stopped or expired")
        }) { error in
            XCTAssertTrue(String(describing: error).contains("cancelled"))
        }
        let entries = try fm.contentsOfDirectory(at: tasks.dir(baseline).deletingLastPathComponent(), includingPropertiesForKeys: nil)
        XCTAssertEqual(entries.map(\.lastPathComponent), ["task-baseline"])
    }
}
