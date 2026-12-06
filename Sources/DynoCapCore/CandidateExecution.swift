import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct CandidateExecution: Codable {
    public let id: String
    public let baseline: String
    public let name: String
    public let exitCode: Int32
    public let workspaceMode: String
}

struct CandidateReservation {
    let id: String
    let baseline: String
    let name: String
    let cancellation: CreationCancellation
}

extension TaskManager {
    typealias CheckCandidate = (String, [String], URL?, URL, Int) throws -> Int32

    func fork(_ baseline: String, name: String, cancellation: CreationCancellation, check: CheckCandidate) throws -> CandidateExecution {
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
        let output = dir(job.id)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        var record = TaskRecord(id: job.id, name: name, runtimes: artifact.runtimes, phase: "starting",
                                runtimeDigest: receipt.runtimeDigest, createdAtUnix: created,
                                expiresAtUnix: created + 7 * 86400, network: .none)
        let disk = output.appendingPathComponent("workspace.ext4")
        let workspace = captured.appendingPathComponent("workspace.tar")
        let history = captured.appendingPathComponent("history.tar")
        let patch = URL(fileURLWithPath: candidate.patch)
        let log = output.appendingPathComponent("verification.stdout")
        var bootAttempted = false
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
            let patchLog = output.appendingPathComponent("patch.stdout")
            let apply = try check(job.id, ["git", "apply", "--whitespace=nowarn", "-"], patch, patchLog, manifest.deadlineSeconds)
            guard apply == 0 else { throw DynoCapError("candidate \(name) patch was rejected (exit \(apply))") }
            let code = try check(job.id, manifest.command, nil, log, manifest.deadlineSeconds)
            try rejectCreationCancellation(cancellation, stage: "candidate verification", name: name, id: job.id)
            record.phase = code == 0 ? "completed" : "failed"
            try save(record)
            try destroy(job.id)
            try fm.removeItem(at: disk)
            return CandidateExecution(id: job.id, baseline: baseline, name: name, exitCode: code,
                                      workspaceMode: cloned ? "copy-on-write" : "archive")
        } catch {
            if bootAttempted {
                do { try destroy(job.id) } catch {
                    condition.lock()
                    candidateTeardownPending.insert(job.id)
                    condition.unlock()
                    throw DynoCapError("candidate \(job.id) teardown failed", recovery: "Run dynocap rm \(job.id) --force --purge.")
                }
            }
            if cancellation.isCancelled {
                try? fm.removeItem(at: output)
                try rejectCreationCancellation(cancellation, stage: "candidate execution", name: name, id: job.id)
            } else {
                try? fm.removeItem(at: disk)
                record.phase = "failed"
                record.message = (error as? DynoCapError)?.message
                try? save(record)
            }
            throw error
        }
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
