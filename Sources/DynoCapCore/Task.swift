#if canImport(Darwin)
import Darwin
#endif
import Foundation

public struct TaskCommand: Codable, Equatable {
    var editorInput: Data?
    public var manifestPath: String?
    public var op: String
    public var name: String?
    public var purge: Bool?
    public var force: Bool?
    public var id: String?
    public var projectPath: String?
    public var repositoryUrl: String?
    public var ref: String?
    public var gitToken: String?
    public var sshKeyPath: String?
    /// How much of a local repository to import: branches (default), head, or none.
    public var history: String?
    public var runtimes: [RuntimeSelection]?
    public var network: NetworkMode?
    public var ttlSeconds: Int?
    public var cpus: Int?
    public var memoryMB: Int?
    public var argv: [String]?
    public var requireOffline: Bool?
    public var permitFiltered: Bool?
    public var reportProgress: Bool?
    public init(op: String) { self.op = op }
}

public struct TaskCommandRecord: Codable {
    var argv: [String]
    var startedAtUnix: Int64
    var endedAtUnix: Int64?
    var exitCode: Int32?
    var error: String?
    var stdout: String
    var stderr: String
    var stdoutBytes: Int64?
    var stderrBytes: Int64?
    var logsTruncated: Bool?
    var outputFormat: String?

    /// A terminal transcript is one file; there is no separate stderr recording.
    var isTerminal: Bool { outputFormat == "terminal" }
    var logFiles: [String] { isTerminal ? [stdout] : [stdout, stderr] }
}

public struct TaskRecord: Codable {
    public var id: String
    public var name: String?
    /// The name cleared by `rm` without `--purge`, so a later `rm NAME --purge` can still find this result until that name is reused.
    public var releasedName: String?
    public var runtimes: [RuntimeSelection]?
    public var phase: String
    public var runtimeDigest: String
    public var createdAtUnix: Int64
    public var expiresAtUnix: Int64
    public var resultDirectory: String?
    public var sourcePath: String?
    public var sourceUrl: String?
    public var sourceRevision: String?
    public var network: NetworkMode
    var evaluationBaseline: EvaluationBaseline?
    var commands: [TaskCommandRecord] = []
    var logBytes: Int = 0
    var message: String?
    var dependencyCacheKey: String?
    var timingsMS: [String: Double] = [:]
}

public struct TaskDescriptor: Codable {
    public var id: String
    public var name: String?
    public var runtimes: [RuntimeSelection]?
    public var phase: String
    public var runtimeDigest: String
    public var createdAtUnix: Int64
    public var expiresAtUnix: Int64
    public var sandboxExpiresAtUnix: Int64?
    public var resultDirectory: String?
    public var sourceUrl: String?
    public var sourceRevision: String?
    public var timingsMS: [String: Double]
    public var network: NetworkMode
    init(_ record: TaskRecord, sandbox: VMRecord? = nil) {
        id = record.id
        name = record.name
        runtimes = record.runtimes
        network = record.network
        phase = record.phase
        runtimeDigest = record.runtimeDigest
        createdAtUnix = record.createdAtUnix
        expiresAtUnix = record.expiresAtUnix
        sandboxExpiresAtUnix = sandbox.flatMap { vm in vm.ttlSeconds.map { vm.createdAtUnix + Int64($0) } }
        resultDirectory = record.resultDirectory
        sourceUrl = record.sourceUrl
        sourceRevision = record.sourceRevision
        timingsMS = record.timingsMS
    }
}

/// Owns task admission, records, host logs and finalization. Runtime contents are opaque.
final class TaskManager {
    typealias Execute = (String, [String], [String], URL?, URL?, Int64) throws -> Data
    let paths: DynoCapPaths
    let arch: String
    let boot: (RunRequest) throws -> VMRecord
    let execute: Execute
    let destroy: (String) throws -> Void
    let namespace = NSRecursiveLock()
    var reservedNames: Set<String> = []
    let condition = NSCondition()
    var current: TaskRecord?
    var busy = false
    var candidateQueue: [CandidateReservation] = []
    var candidateWorkers: [String: CandidateReservation] = [:]
    var candidateTeardownPending: Set<String> = []
    let workspaceTemplateLock = NSLock()
    var active = 0
    var reviewing = false
    let hostTree: (String, [String], URL?, URL?) throws -> Data
    let fm = FileManager.default
    var root: URL { paths.home.appendingPathComponent("tasks") }
    /// Formatted by the first task start after the daemon starts, so an upgraded mkruntime takes effect on restart.
    var workspaceTemplate: URL { paths.cache.appendingPathComponent("workspace-template.ext4") }
    func dir(_ id: String) -> URL { root.appendingPathComponent(id) }
    func save(_ record: TaskRecord) throws {
        try JSONEncoder().encode(record).write(to: dir(record.id).appendingPathComponent("task.json"), options: .atomic)
    }
    func load(_ id: String) throws -> TaskRecord {
        try validateVMName(id)
        return try JSONDecoder().decode(TaskRecord.self, from: Data(contentsOf: dir(id).appendingPathComponent("task.json")))
    }
    init(
        paths: DynoCapPaths, arch: String, boot: @escaping (RunRequest) throws -> VMRecord, execute: @escaping Execute,
        destroy: @escaping (String) throws -> Void,
        hostTree: @escaping (String, [String], URL?, URL?) throws -> Data = { try HostTree.run($0, $1, input: $2, output: $3) }
    ) {
        self.paths = paths
        self.arch = arch
        self.boot = boot
        self.execute = execute
        self.destroy = destroy
        self.hostTree = hostTree
    }
    func recover() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for entry in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard var record = try? load(entry.lastPathComponent) else {
                if entry.lastPathComponent.hasPrefix("task-") { try fm.removeItem(at: entry) }
                continue
            }
            if record.expiresAtUnix <= unixNow() {
                try fm.removeItem(at: entry)
                continue
            }
            if ["running", "finalizing", "starting"].contains(record.phase) {
                record.phase = "interrupted"
                record.message = "daemon restarted; unexported edits were discarded"
                try save(record)
            }
            try? fm.removeItem(at: entry.appendingPathComponent("workspace.ext4"))
            try? fm.removeItem(at: entry.appendingPathComponent("baseline"))
            try? fm.removeItem(at: entry.appendingPathComponent("final"))
            if record.evaluationBaseline == nil { try? fm.removeItem(at: entry.appendingPathComponent("evaluation")) }
            for name in ["evaluation.partial", "git.tar", "result.partial", "export.tar", "import.tar",
                         "preview", "preview.partial", "preview-export.tar", "preview-tree"] {
                try? fm.removeItem(at: entry.appendingPathComponent(name))
            }
        }
        try? fm.removeItem(at: workspaceTemplate)
        try? fm.removeItem(at: paths.home.appendingPathComponent("runtime-candidate"))
        // Seeds predating runtime-declared caches lived in npm-cache and are keyed by retired artifacts.
        try? fm.removeItem(at: paths.home.appendingPathComponent("npm-cache"))
        let seeds = paths.home.appendingPathComponent(DependencyCache.directoryName)
        if let entries = try? fm.contentsOfDirectory(at: seeds, includingPropertiesForKeys: nil) {
            for entry in entries where entry.pathExtension == "partial" { try? fm.removeItem(at: entry) }
        }
        // Abandoned build candidates are never reused as verified runtime artifacts.
        let cache = paths.cache
        if let entries = try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix("runtime-build-") { try? fm.removeItem(at: entry) }
        }
    }
    func sweepExpired() {
        condition.lock()
        defer { condition.unlock() }
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            if let record = try? load(entry.lastPathComponent), record.expiresAtUnix <= unixNow(), record.id != current?.id,
               !candidateQueue.contains(where: { $0.baseline == record.id }),
               !candidateWorkers.values.contains(where: { $0.baseline == record.id || $0.id == record.id }),
               !candidateTeardownPending.contains(record.id) {
                try? fm.removeItem(at: entry)
            }
        }
    }
    func admit() throws {
        condition.lock()
        defer { condition.unlock() }
        guard !busy, !reviewing, candidateWorkers.isEmpty, candidateTeardownPending.isEmpty else {
            throw DynoCapError("one task or runtime preparation may run at a time")
        }
        var used: Int64 = 0
        for entry in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if let record = try? load(entry.lastPathComponent), record.expiresAtUnix <= unixNow(),
               !candidateQueue.contains(where: { $0.baseline == record.id }) {
                try fm.removeItem(at: entry)
            } else {
                used += try treeSize(entry)
            }
        }
        guard used <= (1 << 30) - (256 << 20) else {
            throw DynoCapError("result capacity unavailable; copy/remove results or wait for expiry")
        }
        busy = true
    }
    func release() {
        condition.lock()
        busy = false
        active = 0
        current = nil
        condition.broadcast()
        condition.unlock()
    }
    func start(
        _ command: TaskCommand, evaluation: EvaluationManifest? = nil, cancellation: CreationCancellation = CreationCancellation(),
        progress: (CreationStage) -> Void = { _ in }
    ) throws -> TaskRecord {
        let started = ProcessInfo.processInfo.systemUptime
        var timings: [String: Double] = [:]
        var mark = started
        func measured(_ name: String) {
            let now = ProcessInfo.processInfo.systemUptime
            timings[name] = (now - mark) * 1000
            mark = now
        }
        var command = command
        if command.runtimes == nil { command.runtimes = [ProjectRuntime.choose(projectPath: command.projectPath).runtime] }
        let resolved = try TaskSourceResolver.resolve(command)
        progress(.checkingRuntime)
        // Resolution precedes allocation and runtime requests are never silently substituted.
        let runtime = try RuntimeArtifact.directory(command.runtimes, home: paths.home, arch: arch)
        let artifact = try RuntimeArtifact.resolve(command.runtimes, directory: runtime, arch: arch)
        try RuntimeArtifact.verifyFiles(artifact, directory: runtime)
        try rejectCreationCancellation(cancellation, stage: "admission", name: command.name, id: nil)
        try reserveName(command.name)
        defer { releaseNameReservation(command.name) }
        try admit()
        let id = "task-" + UUID().uuidString.lowercased()
        let directory = dir(id)
        var completed = false
        do {
        try rejectCreationCancellation(cancellation, stage: "admission", name: command.name, id: id)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let input = directory.appendingPathComponent("import.tar")
        let baseline = directory.appendingPathComponent("baseline")
        var gitTar: URL?
        var sourceURL: String?
        var sourceRevision: String?
        var credentialEnv: [String] = []
        progress(.importingSource)
        progress(.creatingWorkspace)
        let disk = directory.appendingPathComponent("workspace.ext4")
        let workspaceJob = BackgroundJob()
        let makeDisk = hostTree
        let template = workspaceTemplate
        workspaceJob.start {
            try cloneWorkspaceDisk(template: template, to: disk) { _ = try makeDisk("dynocap-mkruntime", ["workspace", $0.path], nil, nil) }
        }
        defer { workspaceJob.waitIgnoringError() }
        var record = TaskRecord(
            id: id, name: command.name, runtimes: artifact.runtimes, phase: "starting", runtimeDigest: artifact.artifactDigest,
            createdAtUnix: unixNow(),
            expiresAtUnix: unixNow() + 7 * 86400, network: command.network ?? NetworkMode.none)
        if case .directory(let path) = resolved { record.sourcePath = path }
        if case .guestClone(let repo) = resolved { record.sourceUrl = repo.url }
        do {
            namespace.lock()
            defer { namespace.unlock() }
            try save(record)
            condition.lock()
            current = record
            condition.unlock()
        }
        var request = RunRequest(
            name: id, cpus: command.cpus ?? 2, memoryMB: command.memoryMB ?? 2048, ttlSeconds: command.ttlSeconds, bootTimeoutSeconds: 60,
            network: command.network ?? NetworkMode.none)
        request.runtimeDirectory = runtime.path
        request.workspaceDisk = disk.path
        if request.network == .filtered {
            var repositoryURL: String?
            if case .guestClone(let repo) = resolved { repositoryURL = repo.url }
            request.filteredHosts = FilteredEgress.allowedHosts(runtime: artifact.egressHosts ?? [], repositoryURL: repositoryURL)
        }
        progress(.booting)
        try rejectCreationCancellation(cancellation, stage: "boot", name: command.name, id: id)
        // The guest needs the tree only at upload, so boot runs while the host packs and sanitizes it.
        // A failed snapshot waits for this boot to settle, then cleanup destroys the sandbox.
        let bootJob = BackgroundJob()
        let bootSandbox = boot
        bootJob.start {
            _ = try workspaceJob.wait()
            _ = try bootSandbox(request)
        }
        defer { bootJob.waitIgnoringError() }
        switch resolved {
        case .directory(let source):
            // History and the working tree have separate inputs and outputs. Sanitizing history
            // took 430 ms of a 540 ms snapshot, so the tree is packed beside it.
            let history = directory.appendingPathComponent("history")
            let historyTar = directory.appendingPathComponent("git.tar")
            let historyMode = command.history ?? "branches"
            let importTree = hostTree
            let historyJob = BackgroundJob()
            historyJob.start {
                let imported = String(
                    data: try importTree("dynocap-workspace", ["import-git", source, history.path, historyMode], nil, nil),
                    encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard imported == "git" else { return }
                _ = try importTree("dynocap-workspace", ["pack-git", history.path], nil, historyTar)
                try FileManager.default.removeItem(at: history)
            }
            defer { historyJob.waitIgnoringError() }
            _ = try hostTree("dynocap-workspace", ["pack", source, "project"], nil, input)
            if evaluation == nil { _ = try hostTree("dynocap-workspace", ["unpack", baseline.path], input, nil) }
            _ = try historyJob.wait()
            if fm.fileExists(atPath: historyTar.path) { gitTar = historyTar }
        case .guestClone(let repo):
            sourceURL = repo.url
            if repo.token != nil || repo.sshKeyPath != nil {
                credentialEnv = try GuestGit.secretEnv(repo)
            }
        }
        measured("snapshot")
        // Cleanup waits for the boot either way, so one check covers both overlapping stages.
        let booted = Result { try bootJob.wait() }
        try rejectCreationCancellation(cancellation, stage: "import and boot", name: command.name, id: id)
        timings["workspaceDisk"] = try workspaceJob.wait()
        timings["boot"] = try booted.get()
        // Boot time not hidden behind the snapshot.
        measured("bootWait")
        if record.network == .nat || record.network == .filtered {
            progress(.waitingForNetwork)
            _ = try execute(
                id,
                [
                    "sh", "-c",
                    "i=0; until ip route | grep -q '^default' && grep -q '^nameserver' /etc/resolv.conf; do i=$((i+1)); [ $i -lt 20 ] || exit 1; sleep 1; done",
                ], [], nil, nil, 1 << 20)
        }
        measured("networkReady")
        progress(.populatingWorkspace)
        switch resolved {
        case .directory:
            _ = try execute(id, ["/usr/local/bin/dynocap-agent", "unpack", "/workspace"], [], input, nil, 256 << 20)
            if let gitTar {
                _ = try execute(id, ["/usr/local/bin/dynocap-agent", "unpack", "/workspace"], [], gitTar, nil, 256 << 20)
                if evaluation == nil { try fm.removeItem(at: gitTar) }
            }
        case .guestClone(let repo):
            let pinned = repo.ref.flatMap { CommitID.isValid($0) ? $0 : nil }
            let data = try execute(id, GuestGit.fetch(url: repo.url, ref: repo.ref), credentialEnv, nil, nil, 4 << 20)
            credentialEnv = []
            let revision = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard CommitID.isValid(revision) else { throw DynoCapError("git did not return a commit") }
            if let pinned {
                guard revision == pinned else { throw DynoCapError("git did not return a commit") }
            }
            sourceRevision = revision
            _ = try execute(id, ["/usr/local/bin/dynocap-agent", "pack", "/workspace"], [], nil, input, 256 << 20)
            _ = try hostTree("dynocap-workspace", ["unpack", baseline.path], input, nil)
        }
        _ = try execute(id, ["/usr/local/bin/dynocap-agent", "freeze", "/workspace"], [], nil, nil, 1 << 20)
        if let evaluation {
            _ = try execute(id, ["/bin/sync"], [], nil, nil, 1 << 20)
            try rejectCreationCancellation(cancellation, stage: "baseline capture", name: nil, id: id)
            try publishBaseline(evaluation, record: &record, archive: input, history: gitTar, cancellation: cancellation)
            completed = true
            do { try destroy(id) } catch {
                throw DynoCapError("baseline " + id + " was published, but teardown failed", recovery: "Run dynocap rm " + id + " --force.")
            }
            retainBaselineDisk(record, disk: disk)
            return record
        }
        if fm.fileExists(atPath: input.path) { try fm.removeItem(at: input) }
        measured("upload")
        record.sourceUrl = sourceURL
        record.sourceRevision = sourceRevision
        record.phase = "running"
        progress(.restoringCache)
        record.dependencyCacheKey = try DependencyCache.key(
            baseline: baseline, runtime: artifact, source: record.sourcePath ?? record.sourceUrl)
        if let key = record.dependencyCacheKey, let spec = artifact.dependencyCache {
            try DependencyCache.restore(key: key, spec: spec, home: paths.home, id: id, execute: execute)
        }
        measured("cacheRestore")
        timings["startTotal"] = (ProcessInfo.processInfo.systemUptime - started) * 1000
        record.timingsMS = timings
        condition.lock()
        current = record
        do { try save(record) } catch {
            condition.unlock()
            throw error
        }
        condition.unlock()
        try rejectCreationCancellation(cancellation, stage: "successful creation", name: command.name, id: id)
        completed = true
        return record
        } catch {
            if !completed, !cleanupFailedStart(id) {
                let target = command.name ?? id
                let detail = (error as? DynoCapError)?.message ?? String(describing: error)
                throw DynoCapError(
                    "\(detail) Sandbox \(target) (\(id)) remains after failed cleanup.",
                    recovery: "Run `dynocap rm \(target) --force` to discard it. "
                        + "Other sandboxes and retained results were not removed.")
            }
            throw error
        }
    }
    /// A terminal exec journals one combined transcript in `N.terminal` with format `terminal`.
    func begin(_ name: String, argv: [String], env: [String] = [], terminal: Bool = false) throws -> Int? {
        condition.lock()
        defer { condition.unlock() }
        if candidateWorkers[name] != nil || candidateTeardownPending.contains(name) {
            throw DynoCapError("candidate execution owns this sandbox")
        }
        guard var record = current, record.id == name else { return nil }
        guard !reviewing, record.phase == "running", record.logBytes < 32 << 20 else {
            throw DynoCapError("task is finalizing or its log quota is exhausted")
        }
        if record.dependencyCacheKey != nil {
            let spec = DependencyCache.spec(home: paths.home, runtimeDigest: record.runtimeDigest)
            if spec.map({ !DependencyCache.compatibleCommand(argv: argv, env: env, spec: $0) }) ?? true { record.dependencyCacheKey = nil }
        }
        let index = record.commands.count
        record.commands.append(
            TaskCommandRecord(
                argv: argv, startedAtUnix: unixNow(), stdout: terminal ? "\(index).terminal" : "\(index).stdout",
                stderr: "\(index).stderr", stdoutBytes: 0, stderrBytes: 0, logsTruncated: false,
                outputFormat: terminal ? "terminal" : "separate"))
        guard record.commands.count <= 1000, try JSONEncoder().encode(record).count <= 4 << 20 else {
            throw DynoCapError("task command journal limit exceeded")
        }
        try ensureCommandLogs(directory: dir(name), names: record.commands[index].logFiles)
        current = record
        try save(record)
        active += 1
        return index
    }
    func append(_ name: String, index: Int?, data: Data, stderr: Bool) throws {
        guard let index else { return }
        condition.lock()
        defer { condition.unlock() }
        guard var record = current, record.id == name else { return }
        guard record.logBytes + data.count <= 32 << 20 else {
            record.commands[index].logsTruncated = true
            current = record
            try? save(record)
            throw DynoCapError("task log limit exceeded")
        }
        let path = dir(name).appendingPathComponent(stderr ? record.commands[index].stderr : record.commands[index].stdout)
        if !fm.fileExists(atPath: path.path) { fm.createFile(atPath: path.path, contents: nil) }
        do {
            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        } catch {
            record.commands[index].logsTruncated = true
            current = record
            try? save(record)
            throw error
        }
        if stderr {
            record.commands[index].stderrBytes = (record.commands[index].stderrBytes ?? 0) + Int64(data.count)
        } else {
            record.commands[index].stdoutBytes = (record.commands[index].stdoutBytes ?? 0) + Int64(data.count)
        }
        record.logBytes += data.count
        current = record
    }
    func end(_ name: String, index: Int?, code: Int32?, error: String?) {
        guard let index else { return }
        condition.lock()
        defer { condition.unlock() }
        guard var record = current, record.id == name else { return }
        record.commands[index].endedAtUnix = unixNow()
        record.commands[index].exitCode = code
        record.commands[index].error = error
        current = record
        try? save(record)
        active -= 1
        condition.broadcast()
    }
    func stopped(_ name: String, reason: String) {
        condition.lock()
        defer { condition.unlock() }
        candidateTeardownPending.remove(name)
        condition.broadcast()
        guard var record = current, record.id == name else { return }
        let wasStarting = record.phase == "starting"
        if record.resultDirectory == nil && record.evaluationBaseline == nil {
            record.phase = "interrupted"
            record.message = reason
            for index in record.commands.indices where record.commands[index].endedAtUnix == nil {
                record.commands[index].endedAtUnix = unixNow()
                record.commands[index].error = reason
            }
            try? save(record)
        }
        if record.evaluationBaseline == nil { try? fm.removeItem(at: dir(name).appendingPathComponent("workspace.ext4")) }
        try? fm.removeItem(at: dir(name).appendingPathComponent("baseline"))
        try? fm.removeItem(at: dir(name).appendingPathComponent("final"))
        for path in ["preview", "preview.partial", "preview-export.tar", "preview-tree"] {
            try? fm.removeItem(at: dir(name).appendingPathComponent(path))
        }
        current = nil
        active = 0
        // Startup owns admission until its deferred cleanup has finished.
        busy = wasStarting
        condition.broadcast()
    }
    func recordedNetwork(_ id: String) -> NetworkMode? {
        try? load(id).network
    }

    func finish(_ id: String, requireOffline: Bool, permitFiltered: Bool? = nil) throws -> TaskRecord {
        var mark = ProcessInfo.processInfo.systemUptime
        let saved = try load(id)
        if saved.resultDirectory != nil {
            try destroyPublished(saved)
            return saved
        }
        condition.lock()
        guard !reviewing, var record = current, record.id == id, record.phase == "running" else {
            condition.unlock()
            throw DynoCapError("task is interrupted or already finalizing; unexported edits are unavailable")
        }
        if let message = NetworkAdmission.rejection(
            network: record.network, requireOffline: requireOffline, permitFiltered: permitFiltered,
            offlineMessage: "task requires offline networking"
        ) {
            condition.unlock()
            throw DynoCapError(message)
        }
        try? fm.removeItem(at: dir(id).appendingPathComponent("preview"))
        record.phase = "finalizing"
        current = record
        while active > 0 && current?.id == id { condition.wait() }
        guard let live = current, live.id == id else {
            condition.unlock()
            throw DynoCapError("task stopped during finalization")
        }
        record = live
        condition.unlock()
        let directory = dir(id)
        let stage = directory.appendingPathComponent("result.partial")
        do {
            try? fm.removeItem(at: stage)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            let archive = directory.appendingPathComponent("export.tar")
            _ = try execute(id, ["/usr/local/bin/dynocap-agent", "task-pack", "/workspace"], [], nil, archive, 256 << 20)
            let final = directory.appendingPathComponent("final")
            try? fm.removeItem(at: final)
            _ = try hostTree("dynocap-workspace", ["unpack", final.path], archive, nil)
            try fm.removeItem(at: archive)
            record.timingsMS["export"] = (ProcessInfo.processInfo.systemUptime - mark) * 1000
            mark = ProcessInfo.processInfo.systemUptime
            _ = try hostTree(
                "dynocap-workspace", ["result", directory.appendingPathComponent("baseline").path, final.path, stage.path], nil, nil)
            for cmd in record.commands {
                for name in cmd.logFiles {
                    try publishCommandLog(from: directory.appendingPathComponent(name), to: stage.appendingPathComponent(name))
                }
            }
            try fm.copyItem(
                at: paths.home.appendingPathComponent("runtimes/\(record.runtimeDigest)/runtime.json"),
                to: stage.appendingPathComponent("runtime.json"))
            record.timingsMS["review"] = (ProcessInfo.processInfo.systemUptime - mark) * 1000
            mark = ProcessInfo.processInfo.systemUptime
            if let key = record.dependencyCacheKey {
                try? DependencyCache.publish(
                    seed: DependencyCache.Seed(
                        key: key, runtimeDigest: record.runtimeDigest, source: record.sourcePath ?? record.sourceUrl),
                    finalTree: final, home: paths.home, id: id, execute: execute)
            }
            record.timingsMS["cachePublish"] = (ProcessInfo.processInfo.systemUptime - mark) * 1000
            record.phase = record.commands.contains { $0.exitCode != 0 || $0.error != nil } ? "failed" : "completed"
            record.resultDirectory = directory.appendingPathComponent("result").path
            try JSONEncoder().encode(record).write(to: stage.appendingPathComponent("manifest.json"))
            guard try treeSize(stage) + Int64(JSONEncoder().encode(record).count) <= 256 << 20 else {
                throw DynoCapError("export exceeds 256 MiB including task metadata")
            }
            try fm.moveItem(at: stage, to: URL(fileURLWithPath: record.resultDirectory!))
            for command in record.commands {
                for name in command.logFiles { try? fm.removeItem(at: directory.appendingPathComponent(name)) }
            }
            condition.lock()
            current = record
            do { try save(record) } catch {
                condition.unlock()
                throw error
            }
            condition.unlock()
        } catch {
            try? fm.removeItem(at: stage)
            try? fm.removeItem(at: directory.appendingPathComponent("final"))
            try? fm.removeItem(at: directory.appendingPathComponent("export.tar"))
            condition.lock()
            let published = current?.id == id && current?.resultDirectory != nil
            if var live = current, live.id == id, live.resultDirectory == nil {
                live.phase = "running"
                current = live
                try? save(live)
            }
            condition.unlock()
            if published { throw error }
            throw exportFailure(error, target: saved.name ?? id)
        }
        mark = ProcessInfo.processInfo.systemUptime
        do {
            try destroy(id)
        } catch {
            throw teardownFailure(error, record: record)
        }
        record.timingsMS["destroy"] = (ProcessInfo.processInfo.systemUptime - mark) * 1000
        try save(record)
        try JSONEncoder().encode(record).write(
            to: URL(fileURLWithPath: record.resultDirectory!).appendingPathComponent("manifest.json"), options: .atomic)
        return record
    }

    private func destroyPublished(_ record: TaskRecord) throws {
        do {
            try destroy(record.id)
        } catch {
            throw teardownFailure(error, record: record)
        }
    }

    private func exportFailure(_ error: Error, target: String) -> DynoCapError {
        DynoCapError(
            "export failed: \(error)",
            recovery: "The sandbox is still running and unexported work remains. Retry `dynocap finish \(target)` while the sandbox TTL permits. "
                + "A guest command failure is recorded on the task and does not by itself fail export.")
    }

    private func teardownFailure(_ error: Error, record: TaskRecord) -> DynoCapError {
        let target = record.name ?? record.id
        let result = record.resultDirectory ?? dir(record.id).path
        return DynoCapError(
            "sandbox teardown failed after export: \(error)",
            recovery: "The result remains at \(result). Retry `dynocap finish \(target)` to destroy the sandbox. "
                + "This is a teardown failure, not an export failure or a guest command failure.")
    }
    func verifyRuntime(_ requested: [RuntimeSelection]?) throws -> RuntimeArtifact {
        try admit()
        defer { release() }
        let candidate = paths.home.appendingPathComponent("runtime-candidate")
        if !fm.fileExists(atPath: candidate.path) {
            let runtime = try RuntimeArtifact.directory(requested, home: paths.home, arch: arch)
            let cached = try RuntimeArtifact.resolve(requested, directory: runtime, arch: arch)
            try RuntimeArtifact.verifyFiles(cached, directory: runtime)
            return cached
        }
        defer { try? fm.removeItem(at: candidate) }
        let manifest = try JSONDecoder().decode(
            RuntimeArtifact.self, from: Data(contentsOf: candidate.appendingPathComponent("runtime.json")))
        guard manifest.runtimes == (requested ?? RuntimeArtifact.defaultRuntimes) else {
            throw DynoCapError("candidate does not match requested runtime")
        }
        let artifact = try RuntimeArtifact.resolve(manifest.runtimes, directory: candidate, arch: arch)
        try RuntimeArtifact.verifyFiles(artifact, directory: candidate)
        let disk = candidate.appendingPathComponent("verify.ext4")
        _ = try hostTree("dynocap-mkruntime", ["workspace", disk.path], nil, nil)
        let name = "runtime-verify"
        defer {
            try? destroy(name)
            try? fm.removeItem(at: disk)
        }
        var request = RunRequest(name: name, cpus: 2, memoryMB: 2048, ttlSeconds: 120, bootTimeoutSeconds: 60, network: NetworkMode.none)
        request.runtimeDirectory = candidate.path
        request.workspaceDisk = disk.path
        _ = try boot(request)
        _ = try execute(name, artifact.verificationCommand, [], nil, nil, 1 << 20)
        _ = try execute(name, ["sh", "-c", "! touch /usr/runtime-must-stay-readonly"], [], nil, nil, 1 << 20)
        try destroy(name)
        try fm.removeItem(at: disk)
        let artifacts = paths.home.appendingPathComponent("runtimes")
        try fm.createDirectory(at: artifacts, withIntermediateDirectories: true)
        let dest = artifacts.appendingPathComponent(artifact.artifactDigest)
        var replace = !fm.fileExists(atPath: dest.path)
        if !replace {
            do {
                let existing = try RuntimeArtifact.resolve(artifact.runtimes, directory: dest, arch: arch)
                try RuntimeArtifact.verifyFiles(existing, directory: dest)
                replace = existing.artifactDigest != artifact.artifactDigest
            } catch { replace = true }
        }
        if replace {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: candidate, to: dest)
        } else {
            try fm.removeItem(at: candidate)
        }
        let catalogFile = paths.home.appendingPathComponent("runtime-catalog.json")
        var catalog = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: catalogFile))) ?? [:]
        catalog[RuntimeArtifact.selectionKey(artifact.runtimes, arch: arch)] = artifact.artifactDigest
        try JSONEncoder().encode(catalog).write(to: catalogFile, options: .atomic)
        let referenced = Set(catalog.values)
        for existing in try fm.contentsOfDirectory(at: artifacts, includingPropertiesForKeys: nil)
        where !referenced.contains(existing.lastPathComponent) {
            try? fm.removeItem(at: existing)
        }
        return artifact
    }
}

/// Runs creation work beside the host snapshot. `wait` is safe to call twice and from several threads.
private final class BackgroundJob {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var started = false
    private var error: Error?
    private var milliseconds: Double = 0

    func start(_ body: @escaping () throws -> Void) {
        started = true
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let began = ProcessInfo.processInfo.systemUptime
            do {
                try body()
            } catch {
                self.lock.lock()
                self.error = error
                self.lock.unlock()
            }
            let elapsed = (ProcessInfo.processInfo.systemUptime - began) * 1000
            self.lock.lock()
            self.milliseconds = elapsed
            self.lock.unlock()
            self.group.leave()
        }
    }

    func wait() throws -> Double {
        guard started else { return 0 }
        group.wait()
        lock.lock()
        defer { lock.unlock() }
        if let error { throw error }
        return milliseconds
    }

    func waitIgnoringError() {
        guard started else { return }
        group.wait()
    }
}

/// A fresh workspace filesystem is the same every time. mke2fs took 90-160 ms and a clone 0.2 ms,
/// so one formatted template is cloned per task. Task starts are serialized, so the template has one writer.
func cloneWorkspaceDisk(template: URL, to disk: URL, format: (URL) throws -> Void) throws {
    let fm = FileManager.default
    #if canImport(Darwin)
    if !fm.fileExists(atPath: template.path) {
        let partial = template.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        try fm.createDirectory(at: template.deletingLastPathComponent(), withIntermediateDirectories: true)
        try format(partial)
        try fm.moveItem(at: partial, to: template)
    }
    // Copy-on-write needs the template and the task on one APFS volume; otherwise format in place.
    if clonefile(template.path, disk.path, 0) == 0 { return }
    #endif
    try format(disk)
}

func ensureCommandLogs(directory: URL, names: [String]) throws {
    for name in names {
        let path = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: path.path) { continue }
        guard FileManager.default.createFile(atPath: path.path, contents: Data()) else {
            throw DynoCapError("could not create command log \(name)")
        }
    }
}

func publishCommandLog(from source: URL, to destination: URL) throws {
    if FileManager.default.fileExists(atPath: source.path) {
        try FileManager.default.copyItem(at: source, to: destination)
        return
    }
    guard FileManager.default.createFile(atPath: destination.path, contents: Data()) else {
        throw DynoCapError("could not publish command log \(destination.lastPathComponent)")
    }
}

func treeSize(_ url: URL) throws -> Int64 {
    guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
        return 0
    }
    var total: Int64 = 0
    for case let entry as URL in entries {
        let values = try entry.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        if values.isRegularFile == true {
            if entry.lastPathComponent == "frozen-workspace.ext4" && entry.deletingLastPathComponent().lastPathComponent == "evaluation" {
                total += Int64(try entry.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize ?? values.fileSize ?? 0)
            } else {
                total += Int64(values.fileSize ?? 0)
            }
        }
    }
    return total
}
