import Foundation

struct EvaluationManifest: Codable {
    struct Candidate: Codable {
        var name: String
        var patch: String
    }

    var schemaVersion: Int
    var project: String
    var candidates: [Candidate]
    var command: [String]
    var runtime: String
    var deadlineSeconds: Int
    var concurrency: Int

    static func read(_ path: String) throws -> Self {
        let file = URL(fileURLWithPath: path)
        let bytes = try boundedInput(file, limit: 1 << 20)
        var manifest: Self
        do { manifest = try JSONDecoder().decode(Self.self, from: bytes) } catch {
            throw usageError("invalid evaluation manifest: " + String(describing: error))
        }
        guard manifest.schemaVersion == 1, !manifest.project.isEmpty,
              !manifest.candidates.isEmpty, (1...86400).contains(manifest.deadlineSeconds),
              manifest.concurrency > 0, let executable = manifest.command.first, !executable.isEmpty,
              !manifest.command.contains(where: { $0.utf8.contains(0) }) else {
            throw usageError("invalid evaluation manifest version, project, candidates, command, deadline or concurrency")
        }
        func absolute(_ value: String) -> String {
            URL(fileURLWithPath: value, relativeTo: file.deletingLastPathComponent()).standardizedFileURL.path
        }
        manifest.project = absolute(manifest.project)
        var names = Set<String>()
        for index in manifest.candidates.indices {
            let candidate = manifest.candidates[index]
            try rethrowUsage { try validateVMName(candidate.name) }
            guard names.insert(candidate.name).inserted, !candidate.patch.isEmpty else {
                throw usageError("each candidate needs a unique name and patch path")
            }
            manifest.candidates[index].patch = absolute(candidate.patch)
        }
        return manifest
    }
}

// Open without blocking on special files; inspect and read the same descriptor.
private func boundedInput(_ url: URL, limit: Int) throws -> Data {
    let fd = open(url.path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { throw DynoCapError("cannot open " + url.path) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit else {
        throw DynoCapError("expected a regular file within the evaluation size limit: " + url.path)
    }
    let data = try file.read(upToCount: Int(info.st_size) + 1) ?? Data()
    guard data.count <= limit, data.count == info.st_size else { throw DynoCapError("input changed size during capture: " + url.path) }
    return data
}

public struct EvaluationBaseline: Codable {
    public let schemaVersion: Int
    public let id: String
    public let directory: String
    public let workspaceSHA256: String
    public let historySHA256: String?
    public let runtimeDigest: String
    public let patchDigests: [String: String]
    public let expiresAtUnix: Int64

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(id, forKey: .id)
        try values.encode(directory, forKey: .directory)
        try values.encode(workspaceSHA256, forKey: .workspaceSHA256)
        try values.encode(historySHA256, forKey: .historySHA256)
        try values.encode(runtimeDigest, forKey: .runtimeDigest)
        try values.encode(patchDigests, forKey: .patchDigests)
        try values.encode(expiresAtUnix, forKey: .expiresAtUnix)
    }
}

extension TaskManager {
    func publishBaseline(_ evaluation: EvaluationManifest, record: inout TaskRecord, archive: URL, history: URL?,
                         cancellation: CreationCancellation = CreationCancellation()) throws {
        let directory = dir(record.id)
        let stage = directory.appendingPathComponent("evaluation.partial", isDirectory: true)
        let destination = directory.appendingPathComponent("evaluation", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let workspace = stage.appendingPathComponent("workspace.tar")
        try fm.moveItem(at: archive, to: workspace)
        let historyFile = stage.appendingPathComponent("history.tar")
        if let history { try fm.moveItem(at: history, to: historyFile) }
        var remaining = (256 << 20) - Int(try treeSize(stage))
        var captured = evaluation
        var digests: [String: String] = [:]
        for (index, candidate) in evaluation.candidates.enumerated() {
            guard remaining >= 0 else { throw DynoCapError("evaluation baseline exceeds 256 MiB") }
            let patch = try boundedInput(URL(fileURLWithPath: candidate.patch), limit: remaining)
            let filename = "candidate-\(index).patch"
            try patch.write(to: stage.appendingPathComponent(filename))
            captured.candidates[index].patch = filename
            digests[candidate.name] = try dataDigest(patch)
            remaining -= patch.count
        }
        let receipt = EvaluationBaseline(schemaVersion: 1, id: record.id, directory: destination.path,
                                         workspaceSHA256: try fileDigest(workspace),
                                         historySHA256: history == nil ? nil : try fileDigest(historyFile),
                                         runtimeDigest: record.runtimeDigest, patchDigests: digests, expiresAtUnix: record.expiresAtUnix)
        try JSONEncoder().encode(captured).write(to: stage.appendingPathComponent("evaluation.json"))
        let receiptData = try JSONEncoder().encode(receipt)
        guard receiptData.count < GuestProtocol.maxFrame else { throw DynoCapError("evaluation receipt exceeds control frame limit") }
        try receiptData.write(to: stage.appendingPathComponent("baseline.json"))
        guard try treeSize(stage) <= 256 << 20 else { throw DynoCapError("evaluation baseline exceeds 256 MiB") }
        condition.lock()
        defer { condition.unlock() }
        try rejectCreationCancellation(cancellation, stage: "baseline publication", name: nil, id: record.id)
        guard current?.id == record.id, current?.phase == "starting" else { throw DynoCapError("baseline capture interrupted") }
        try fm.moveItem(at: stage, to: destination)
        record.evaluationBaseline = receipt
        record.phase = "completed"
        try save(record)
        current = record
    }
}

func parseBaseline(_ args: [String], _ prefix: inout InvocationPrefix) throws -> CLICommand {
    var reader = OptionReader(args: args)
    var path: String?
    while let token = try reader.next() {
        switch token {
        case .flag(let name, let inline):
            guard try consumeGlobal(name, inline, reader: &reader, prefix: &prefix) else { throw usageError("unknown flag " + name) }
        case .positional(let value):
            guard path == nil else { throw usageError("baseline expects one manifest") }
            path = URL(fileURLWithPath: value).standardizedFileURL.path
        case .separator: throw usageError("unexpected argument --")
        }
    }
    if prefix.help || prefix.version { return .help(topic: ["baseline"]) }
    guard let path else { throw usageError("usage: dynocap baseline MANIFEST") }
    return .baseline(path)
}
