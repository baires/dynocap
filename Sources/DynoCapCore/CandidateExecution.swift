import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct CandidateLogs: Codable, Equatable {
    enum CodingKeys: String, CodingKey { case patch, verification }
    public var patch: String?
    public var verification: String?

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(patch, forKey: .patch)
        try values.encode(verification, forKey: .verification)
    }

    public init(patch: String?, verification: String?) {
        self.patch = patch
        self.verification = verification
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        patch = try values.decodeIfPresent(String.self, forKey: .patch)
        verification = try values.decodeIfPresent(String.self, forKey: .verification)
    }
}

/// Versioned result of one candidate evaluation. `outcome` is the distinction an agent parses.
public struct CandidateResult: Codable, Equatable {
    public typealias Logs = CandidateLogs

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, baseline, name, patchDigest, runtime, command, outcome, exitCode, patchApplied, durationMS
        case sensitivePaths, logs, resultDirectory, expiresAtUnix, workspaceMode, message
    }

    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var id: String
    public var baseline: String
    public var name: String
    public var patchDigest: String
    public var runtime: String
    public var command: [String]
    public var outcome: String
    public var exitCode: Int32?
    public var patchApplied: Bool
    public var durationMS: Int64
    public var sensitivePaths: [SensitiveChange]
    public var logs: Logs
    public var resultDirectory: String
    public var expiresAtUnix: Int64
    public var workspaceMode: String?
    public var message: String?

    public init(
        schemaVersion: Int, id: String, baseline: String, name: String, patchDigest: String, runtime: String, command: [String],
        outcome: String, exitCode: Int32?, patchApplied: Bool, durationMS: Int64, sensitivePaths: [SensitiveChange], logs: Logs,
        resultDirectory: String, expiresAtUnix: Int64, workspaceMode: String?, message: String?
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.baseline = baseline
        self.name = name
        self.patchDigest = patchDigest
        self.runtime = runtime
        self.command = command
        self.outcome = outcome
        self.exitCode = exitCode
        self.patchApplied = patchApplied
        self.durationMS = durationMS
        self.sensitivePaths = sensitivePaths
        self.logs = logs
        self.resultDirectory = resultDirectory
        self.expiresAtUnix = expiresAtUnix
        self.workspaceMode = workspaceMode
        self.message = message
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(id, forKey: .id)
        try values.encode(baseline, forKey: .baseline)
        try values.encode(name, forKey: .name)
        try values.encode(patchDigest, forKey: .patchDigest)
        try values.encode(runtime, forKey: .runtime)
        try values.encode(command, forKey: .command)
        try values.encode(outcome, forKey: .outcome)
        try values.encode(exitCode, forKey: .exitCode)
        try values.encode(patchApplied, forKey: .patchApplied)
        try values.encode(durationMS, forKey: .durationMS)
        try values.encode(sensitivePaths, forKey: .sensitivePaths)
        try values.encode(logs, forKey: .logs)
        try values.encode(resultDirectory, forKey: .resultDirectory)
        try values.encode(expiresAtUnix, forKey: .expiresAtUnix)
        try values.encode(workspaceMode, forKey: .workspaceMode)
        try values.encode(message, forKey: .message)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        id = try values.decode(String.self, forKey: .id)
        baseline = try values.decode(String.self, forKey: .baseline)
        name = try values.decode(String.self, forKey: .name)
        patchDigest = try values.decode(String.self, forKey: .patchDigest)
        runtime = try values.decode(String.self, forKey: .runtime)
        command = try values.decode([String].self, forKey: .command)
        outcome = try values.decode(String.self, forKey: .outcome)
        exitCode = try values.decodeIfPresent(Int32.self, forKey: .exitCode)
        patchApplied = try values.decodeIfPresent(Bool.self, forKey: .patchApplied) ?? false
        durationMS = try values.decode(Int64.self, forKey: .durationMS)
        sensitivePaths = try values.decodeIfPresent([SensitiveChange].self, forKey: .sensitivePaths) ?? []
        logs = try values.decode(Logs.self, forKey: .logs)
        resultDirectory = try values.decode(String.self, forKey: .resultDirectory)
        expiresAtUnix = try values.decode(Int64.self, forKey: .expiresAtUnix)
        workspaceMode = try values.decodeIfPresent(String.self, forKey: .workspaceMode)
        message = try values.decodeIfPresent(String.self, forKey: .message)
    }
}

public func candidateResultSummary(_ result: CandidateResult) -> String {
    switch result.outcome {
    case CandidateOutcome.passed:
        return "Candidate \(result.name) (\(result.id)) passed."
    case CandidateOutcome.checkFailed:
        return "Candidate \(result.name) (\(result.id)) failed its check (exit \(result.exitCode ?? 1))."
    case CandidateOutcome.patchRejected:
        return "Candidate \(result.name) (\(result.id)) patch was rejected (exit \(result.exitCode ?? 1))."
    case CandidateOutcome.timeout:
        return "Candidate \(result.name) (\(result.id)) timed out."
    default:
        let detail = result.message ?? "sandbox execution failed"
        return "Candidate \(result.name) (\(result.id)) infrastructure failure: \(detail)."
    }
}

enum CandidateOutcome {
    static let passed = "passed"
    static let checkFailed = "check_failed"
    static let patchRejected = "patch_rejected"
    static let timeout = "timeout"
    static let infrastructureFailure = "infrastructure_failure"
}

struct CandidateReservation {
    let id: String
    let baseline: String
    let name: String
    let cancellation: CreationCancellation
}

extension TaskManager {
    typealias CheckCandidate = (String, [String], URL?, URL, Int) throws -> Int32

    func fork(_ baseline: String, name: String, cancellation: CreationCancellation, check: CheckCandidate) throws -> CandidateResult {
        try validateTaskName(name)
        let job = CandidateReservation(id: "task-" + UUID().uuidString.lowercased(), baseline: baseline, name: name, cancellation: cancellation)
        let receipt = try enqueueCandidate(job)
        defer {
            condition.lock()
            candidateQueue.removeAll { $0.id == job.id }
            candidateWorkers.removeValue(forKey: job.id)
            condition.broadcast()
            condition.unlock()
        }

        let captured = dir(receipt.id).appendingPathComponent("evaluation")
        let manifest = try EvaluationManifest.read(captured.appendingPathComponent("evaluation.json").path)
        guard let candidate = manifest.candidates.first(where: { $0.name == name }) else {
            throw DynoCapError("candidate \(name) was not declared in baseline \(baseline)")
        }
        let runtime = paths.home.appendingPathComponent("runtimes").appendingPathComponent(receipt.runtimeDigest)
        let artifact = try RuntimeArtifact.resolve(runtimeSelections(manifest.runtime), directory: runtime, arch: arch)
        guard artifact.artifactDigest == receipt.runtimeDigest else { throw DynoCapError("baseline runtime digest changed") }
        try RuntimeArtifact.verifyFiles(artifact, directory: runtime)
        try awaitCandidateSlot(job, limit: manifest.concurrency)

        let created = unixNow()
        let started = ProcessInfo.processInfo.systemUptime
        let output = dir(job.id)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        var record = TaskRecord(id: job.id, name: name, runtimes: artifact.runtimes, phase: "starting",
                                runtimeDigest: receipt.runtimeDigest, createdAtUnix: created,
                                expiresAtUnix: created + 7 * 86400, network: .none)
        let disk = output.appendingPathComponent("workspace.ext4")
        let workspace = captured.appendingPathComponent("workspace.tar")
        let history = captured.appendingPathComponent("history.tar")
        let patch = URL(fileURLWithPath: candidate.patch)
        let patchLog = output.appendingPathComponent("patch.stdout")
        let log = output.appendingPathComponent("verification.stdout")
        var bootAttempted = false
        var workspaceMode: String?
        var patchApplied = false
        func elapsed() -> Int64 { Int64((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        func publish(_ outcome: String, exitCode: Int32?, message: String?) throws -> CandidateResult {
            let publication = CandidatePublication(
                baseline: baseline, patchDigest: receipt.patchDigests[name] ?? "", runtime: manifest.runtime,
                command: manifest.command, outcome: outcome, exitCode: exitCode, patchApplied: patchApplied, durationMS: elapsed(),
                workspaceMode: workspaceMode, message: message, patchLog: patchLog, verificationLog: log, patchFile: patch)
            return try publishCandidateResult(&record, publication)
        }
        func teardown() throws {
            guard bootAttempted else { return }
            do { try destroy(job.id) } catch {
                condition.lock()
                candidateTeardownPending.insert(job.id)
                condition.unlock()
                let kept = record.resultDirectory ?? output.path
                throw DynoCapError(
                    "candidate \(job.id) teardown failed",
                    recovery: "The result remains at \(kept). Run dynocap rm \(job.id) --force --purge.")
            }
        }
        do {
            try save(record)
            guard try fileDigest(workspace) == receipt.workspaceSHA256,
                  try fileDigest(patch) == receipt.patchDigests[name] else {
                throw DynoCapError("baseline input digest mismatch")
            }
            if let expected = receipt.historySHA256, try fileDigest(history) != expected {
                throw DynoCapError("baseline history digest mismatch")
            }
            let cloned = try makeCandidateDisk(disk, baseline: captured.appendingPathComponent("frozen-workspace.ext4"))
            workspaceMode = cloned ? "copy-on-write" : "archive"
            try rejectCreationCancellation(cancellation, stage: "candidate boot", name: name, id: job.id)
            var request = RunRequest(name: job.id, cpus: 2, memoryMB: 2048, ttlSeconds: 1800, bootTimeoutSeconds: 60, network: NetworkMode.none)
            request.createdAtUnix = created
            request.runtimeDirectory = runtime.path
            request.workspaceDisk = disk.path
            bootAttempted = true
            let watcher = DispatchSource.makeTimerSource(queue: .global())
            watcher.schedule(deadline: .now(), repeating: .milliseconds(100))
            watcher.setEventHandler { [weak self] in
                if cancellation.isCancelled { try? self?.destroy(job.id) }
            }
            watcher.resume()
            defer { watcher.cancel() }
            _ = try boot(request)
            try rejectCreationCancellation(cancellation, stage: "candidate import", name: name, id: job.id)
            let agent = "/usr/local/bin/dynocap-agent"
            if !cloned {
                _ = try execute(job.id, [agent, "unpack", "/workspace"], [], workspace, nil, 256 << 20)
                if receipt.historySHA256 != nil {
                    _ = try execute(job.id, [agent, "unpack", "/workspace"], [], history, nil, 256 << 20)
                }
            }
            record.phase = "running"
            try save(record)
            let apply = try check(job.id, ["git", "apply", "--whitespace=nowarn", "-"], patch, patchLog, manifest.deadlineSeconds)
            if apply == 124 { return try finishCandidate(publish(CandidateOutcome.timeout, exitCode: 124, message: nil), teardown: teardown, disk: disk) }
            if apply != 0 {
                return try finishCandidate(publish(CandidateOutcome.patchRejected, exitCode: apply, message: nil), teardown: teardown, disk: disk)
            }
            patchApplied = true
            let code = try check(job.id, manifest.command, nil, log, manifest.deadlineSeconds)
            try rejectCreationCancellation(cancellation, stage: "candidate verification", name: name, id: job.id)
            let outcome = code == 0 ? CandidateOutcome.passed : (code == 124 ? CandidateOutcome.timeout : CandidateOutcome.checkFailed)
            return try finishCandidate(publish(outcome, exitCode: code, message: nil), teardown: teardown, disk: disk)
        } catch {
            if record.resultDirectory != nil { throw error }
            if cancellation.isCancelled {
                try? fm.removeItem(at: output)
                try rejectCreationCancellation(cancellation, stage: "candidate execution", name: name, id: job.id)
            }
            let classified = candidateFailure(error)
            let result = try publish(classified.outcome, exitCode: classified.exitCode, message: classified.message)
            try teardown()
            try? fm.removeItem(at: disk)
            return result
        }
    }

    private func finishCandidate(_ result: CandidateResult, teardown: () throws -> Void, disk: URL) throws -> CandidateResult {
        try teardown()
        try? fm.removeItem(at: disk)
        return result
    }

    private func publishCandidateResult(_ record: inout TaskRecord, _ publication: CandidatePublication) throws -> CandidateResult {
        let directory = dir(record.id)
        let stage = directory.appendingPathComponent("result.partial")
        try? fm.removeItem(at: stage)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let resultDir = directory.appendingPathComponent("result")
        var logs = CandidateLogs(patch: nil, verification: nil)
        let patchText = (try? String(contentsOf: publication.patchFile, encoding: .utf8)) ?? ""
        if fm.fileExists(atPath: publication.patchLog.path) {
            try fm.copyItem(at: publication.patchLog, to: stage.appendingPathComponent("patch.stdout"))
            logs.patch = resultDir.appendingPathComponent("patch.stdout").path
        }
        if fm.fileExists(atPath: publication.verificationLog.path) {
            try fm.copyItem(at: publication.verificationLog, to: stage.appendingPathComponent("verification.stdout"))
            logs.verification = resultDir.appendingPathComponent("verification.stdout").path
        }
        if fm.fileExists(atPath: publication.patchFile.path) {
            try fm.copyItem(at: publication.patchFile, to: stage.appendingPathComponent("candidate.patch"))
        }
        let result = CandidateResult(
            schemaVersion: CandidateResult.currentSchemaVersion, id: record.id, baseline: publication.baseline, name: record.name ?? "",
            patchDigest: publication.patchDigest, runtime: publication.runtime, command: publication.command, outcome: publication.outcome,
            exitCode: publication.exitCode, patchApplied: publication.patchApplied, durationMS: publication.durationMS,
            sensitivePaths: sensitivePatchFindings(patchText), logs: logs, resultDirectory: resultDir.path,
            expiresAtUnix: record.expiresAtUnix, workspaceMode: publication.workspaceMode, message: publication.message)
        try JSONEncoder().encode(result).write(to: stage.appendingPathComponent("result.json"))
        record.phase = publication.outcome == CandidateOutcome.passed ? "completed" : "failed"
        record.message = publication.message
        record.resultDirectory = resultDir.path
        try fm.moveItem(at: stage, to: resultDir)
        try save(record)
        return result
    }

    func candidateNameReserved(_ name: String) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return candidateQueue.contains { $0.name == name } || candidateWorkers.values.contains { $0.name == name }
    }

    func cancelCandidate(_ name: String) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard let job = candidateQueue.first(where: { $0.name == name || $0.id == name }) ??
            candidateWorkers.values.first(where: { $0.name == name || $0.id == name }) else { return false }
        job.cancellation.cancel()
        condition.broadcast()
        while candidateQueue.contains(where: { $0.id == job.id }) || candidateWorkers[job.id] != nil { condition.wait() }
        return !candidateTeardownPending.contains(job.id)
    }

    private func enqueueCandidate(_ job: CandidateReservation) throws -> EvaluationBaseline {
        try reserveName(job.name)
        defer { releaseNameReservation(job.name) }
        condition.lock()
        defer { condition.unlock() }
        let baseline = try load(job.baseline)
        guard let receipt = baseline.evaluationBaseline, receipt.expiresAtUnix > unixNow(), baseline.phase == "completed" else {
            throw DynoCapError("evaluation baseline unavailable or expired: \(job.baseline)", code: .notFound)
        }
        candidateQueue.append(job)
        return receipt
    }

    private func awaitCandidateSlot(_ job: CandidateReservation, limit: Int) throws {
        condition.lock()
        defer { condition.unlock() }
        while true {
            try rejectCreationCancellation(job.cancellation, stage: "candidate queue", name: job.name, id: nil)
            let used = candidateWorkers.values.filter { $0.baseline == job.baseline }.count
            let first = candidateQueue.first { $0.baseline == job.baseline }
            // Each candidate consumes two CPUs and 2 GiB. Reserve at most four CPUs and 4 GiB.
            if !busy, candidateWorkers.count + candidateTeardownPending.count < 2, used < limit, first?.id == job.id {
                candidateQueue.removeAll { $0.id == job.id }
                candidateWorkers[job.id] = job
                return
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.1))
        }
    }

    func retainBaselineDisk(_ record: TaskRecord, disk: URL) {
        defer { try? fm.removeItem(at: disk) }
        guard let receipt = record.evaluationBaseline else { return }
        let target = URL(fileURLWithPath: receipt.directory)
        guard let size = try? disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize,
              let captured = try? treeSize(target), captured + Int64(size) <= 256 << 20 else { return }
        try? fm.moveItem(at: disk, to: target.appendingPathComponent("frozen-workspace.ext4"))
    }

    private func makeCandidateDisk(_ disk: URL, baseline: URL) throws -> Bool {
        #if canImport(Darwin)
        if clonefile(baseline.path, disk.path, 0) == 0 { return true }
        #endif
        workspaceTemplateLock.lock()
        defer { workspaceTemplateLock.unlock() }
        try cloneWorkspaceDisk(template: workspaceTemplate, to: disk) {
            _ = try hostTree("dynocap-mkruntime", ["workspace", $0.path], nil, nil)
        }
        return false
    }
}

private struct CandidatePublication {
    var baseline: String
    var patchDigest: String
    var runtime: String
    var command: [String]
    var outcome: String
    var exitCode: Int32?
    var patchApplied: Bool
    var durationMS: Int64
    var workspaceMode: String?
    var message: String?
    var patchLog: URL
    var verificationLog: URL
    var patchFile: URL
}

private struct CandidateFailure {
    var outcome: String
    var exitCode: Int32?
    var message: String
}

/// Command-deadline failures stay `timeout`. Every other thrown failure is infrastructure.
private func candidateFailure(_ error: Error) -> CandidateFailure {
    let failure = error as? DynoCapError ?? DynoCapError(String(describing: error))
    if failure.code == .commandTimeout || failure.message == "internal command timed out" {
        return CandidateFailure(outcome: CandidateOutcome.timeout, exitCode: 124, message: failure.message)
    }
    return CandidateFailure(outcome: CandidateOutcome.infrastructureFailure, exitCode: nil, message: failure.message)
}

func parseFork(_ args: [String], _ prefix: inout InvocationPrefix) throws -> TaskCommand {
    var reader = OptionReader(args: args)
    var values: [String] = []
    while let token = try reader.next() {
        switch token {
        case .flag(let flag, let inline):
            guard try consumeGlobal(flag, inline, reader: &reader, prefix: &prefix) else { throw usageError("unknown flag " + flag) }
        case .positional(let value): values.append(value)
        case .separator: throw usageError("unexpected argument --")
        }
    }
    var command = TaskCommand(op: "fork")
    if prefix.help || prefix.version { return command }
    guard values.count == 2 else { throw usageError("usage: dynocap fork BASELINE NAME") }
    command.id = values[0]
    command.name = values[1]
    return command
}
