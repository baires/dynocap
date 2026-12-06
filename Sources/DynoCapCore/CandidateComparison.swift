import Foundation

private let sensitiveDirectories = [
    ".github": "CI workflows and actions run with repository secrets",
    ".gitlab": "CI configuration", ".circleci": "CI configuration", ".buildkite": "CI configuration",
    ".husky": "Git hooks run on commit", ".githooks": "Git hooks", ".vscode": "editor tasks and settings can run commands",
    ".idea": "editor run configurations", ".devcontainer": "container definition runs on open",
]

private let sensitiveFiles = [
    ".envrc": "direnv runs it on cd", ".gitattributes": "Git filters and diff drivers", ".gitmodules": "submodule URLs",
    ".gitlab-ci.yml": "CI configuration", ".travis.yml": "CI configuration", "azure-pipelines.yml": "CI configuration",
    ".pre-commit-config.yaml": "pre-commit hooks", "lefthook.yml": "Git hooks", ".npmrc": "npm registry and script settings",
    ".yarnrc": "Yarn settings", ".yarnrc.yml": "Yarn settings and plugins", "package.json": "npm scripts run on install and test",
    "Makefile": "build commands", "setup.py": "runs on install", "pyproject.toml": "build backend and scripts",
    "go.mod": "module replacements", "Dockerfile": "image build commands", "justfile": "build commands",
]

/// Paths in a candidate patch that can run code on the host or in CI once applied.
func sensitivePatchFindings(_ patch: String) -> [SensitiveChange] {
    var findings: [SensitiveChange] = []
    var path: String?
    var added = false
    var deleted = false
    var executable = false
    func flush() {
        defer { path = nil; added = false; deleted = false; executable = false }
        guard let path, !deleted, let reason = sensitivePatchReason(path, executable: executable) else { return }
        findings.append(SensitiveChange(path: path, kind: added ? "added" : "modified", reason: reason))
    }
    for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = String(raw)
        if line.hasPrefix("diff --git ") {
            flush()
            path = gitNewPath(line)
        } else if line.hasPrefix("new file mode ") {
            added = true
            executable = line.contains("755")
        } else if line.hasPrefix("deleted file mode ") {
            deleted = true
        }
    }
    flush()
    return findings
}

private func gitNewPath(_ header: String) -> String? {
    guard let range = header.range(of: " b/", options: .backwards) else { return nil }
    let path = String(header[range.upperBound...])
    return path.isEmpty || path == "/dev/null" ? nil : path
}

private func sensitivePatchReason(_ path: String, executable: Bool) -> String? {
    let parts = path.split(separator: "/").map(String.init)
    guard let name = parts.last else { return nil }
    if let reason = sensitiveDirectories[parts[0]] { return reason }
    if let reason = sensitiveFiles[name] { return reason }
    if executable { return "becomes executable" }
    return nil
}

public struct CandidateSummary: Codable, Equatable {
    public var name: String
    public var id: String
    public var baseline: String
    public var outcome: String
    public var exitCode: Int32?
    public var durationMS: Int64
    public var patchApplied: Bool
    public var patchDigest: String
    public var sensitivePaths: [SensitiveChange]
    public var resultDirectory: String
    public var expiresAtUnix: Int64

    enum CodingKeys: String, CodingKey {
        case name, id, baseline, outcome, exitCode, durationMS, patchApplied, patchDigest, sensitivePaths, resultDirectory, expiresAtUnix
    }

    init(_ result: CandidateResult) {
        name = result.name
        id = result.id
        baseline = result.baseline
        outcome = result.outcome
        exitCode = result.exitCode
        durationMS = result.durationMS
        patchApplied = result.patchApplied
        patchDigest = result.patchDigest
        sensitivePaths = result.sensitivePaths
        resultDirectory = result.resultDirectory
        expiresAtUnix = result.expiresAtUnix
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(name, forKey: .name)
        try values.encode(id, forKey: .id)
        try values.encode(baseline, forKey: .baseline)
        try values.encode(outcome, forKey: .outcome)
        try values.encode(exitCode, forKey: .exitCode)
        try values.encode(durationMS, forKey: .durationMS)
        try values.encode(patchApplied, forKey: .patchApplied)
        try values.encode(patchDigest, forKey: .patchDigest)
        try values.encode(sensitivePaths, forKey: .sensitivePaths)
        try values.encode(resultDirectory, forKey: .resultDirectory)
        try values.encode(expiresAtUnix, forKey: .expiresAtUnix)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        id = try values.decode(String.self, forKey: .id)
        baseline = try values.decode(String.self, forKey: .baseline)
        outcome = try values.decode(String.self, forKey: .outcome)
        exitCode = try values.decodeIfPresent(Int32.self, forKey: .exitCode)
        durationMS = try values.decode(Int64.self, forKey: .durationMS)
        patchApplied = try values.decode(Bool.self, forKey: .patchApplied)
        patchDigest = try values.decode(String.self, forKey: .patchDigest)
        sensitivePaths = try values.decode([SensitiveChange].self, forKey: .sensitivePaths)
        resultDirectory = try values.decode(String.self, forKey: .resultDirectory)
        expiresAtUnix = try values.decode(Int64.self, forKey: .expiresAtUnix)
    }
}

public struct CandidateExport: Codable, Equatable {
    public var name: String
    public var id: String
    public var outcome: String
    public var patch: String
    public var patchDigest: String
    public var applyCommand: String
    public var sensitivePaths: [SensitiveChange]
    public var hostCheckout: String
    public var resultDirectory: String
    public var expiresAtUnix: Int64
}

public struct CandidateComparison: Codable, Equatable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var candidates: [CandidateSummary]
    public var export: CandidateExport?

    enum CodingKeys: String, CodingKey { case schemaVersion, candidates, export }

    public init(schemaVersion: Int, candidates: [CandidateSummary], export: CandidateExport?) {
        self.schemaVersion = schemaVersion
        self.candidates = candidates
        self.export = export
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(candidates, forKey: .candidates)
        try values.encode(export, forKey: .export)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        candidates = try values.decode([CandidateSummary].self, forKey: .candidates)
        export = try values.decodeIfPresent(CandidateExport.self, forKey: .export)
    }
}

extension TaskManager {
    func compareCandidates(_ names: [String], select: String?) throws -> CandidateComparison {
        var results: [CandidateResult] = []
        for name in names { results.append(try candidateResult(name)) }
        let export: CandidateExport?
        if let select {
            export = try exportCandidate(select, known: results)
        } else {
            export = nil
        }
        return CandidateComparison(schemaVersion: CandidateComparison.currentSchemaVersion, candidates: results.map(CandidateSummary.init), export: export)
    }

    private func exportCandidate(_ name: String, known: [CandidateResult]) throws -> CandidateExport {
        guard let result = known.first(where: { $0.name == name || $0.id == name }) else {
            throw usageError("--select must name one of the candidates being compared")
        }
        guard result.patchApplied else {
            throw DynoCapError(
                "candidate \(result.name) has no verified patch (\(result.outcome))",
                recovery: "Select a candidate whose patch applied. A rejected patch, an infrastructure failure, "
                    + "and a timeout during patch apply have nothing to export.")
        }
        let directory = URL(fileURLWithPath: result.resultDirectory)
        let retained = directory.appendingPathComponent("candidate.patch")
        let bytes = try Data(contentsOf: retained)
        guard try dataDigest(bytes) == result.patchDigest else {
            throw DynoCapError("retained candidate patch does not match its digest")
        }
        let partial = directory.appendingPathComponent("export.partial", isDirectory: true)
        try? fm.removeItem(at: partial)
        try fm.createDirectory(at: partial, withIntermediateDirectories: false)
        let staged = partial.appendingPathComponent("changes.patch")
        try bytes.write(to: staged)
        let destination = directory.appendingPathComponent("changes.patch")
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: staged, to: destination)
        try? fm.removeItem(at: partial)
        let patch = destination.path
        return CandidateExport(
            name: result.name, id: result.id, outcome: result.outcome, patch: patch, patchDigest: result.patchDigest,
            applyCommand: "git apply --check \(shellQuote(patch)) && git apply \(shellQuote(patch))",
            sensitivePaths: result.sensitivePaths, hostCheckout: "unchanged", resultDirectory: result.resultDirectory,
            expiresAtUnix: result.expiresAtUnix)
    }

    private func candidateResult(_ target: String) throws -> CandidateResult {
        let record = try candidateRecord(target)
        let file = URL(fileURLWithPath: record.resultDirectory ?? "").appendingPathComponent("result.json")
        guard let directory = record.resultDirectory, fm.fileExists(atPath: file.path),
              let result = try? JSONDecoder().decode(CandidateResult.self, from: Data(contentsOf: file)),
              result.id == record.id else {
            throw DynoCapError(
                "candidate result not found: \(target)", code: .notFound,
                recovery: "Run dynocap fork BASELINE NAME, then compare that candidate.")
        }
        guard directory == result.resultDirectory else {
            throw DynoCapError("candidate result not found: \(target)", code: .notFound)
        }
        return result
    }

    private func candidateRecord(_ target: String) throws -> TaskRecord {
        try validateVMName(target)
        let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            guard let record = try? load(entry.lastPathComponent), record.id == target || record.name == target else { continue }
            let result = URL(fileURLWithPath: record.resultDirectory ?? dir(record.id).appendingPathComponent("result").path)
                .appendingPathComponent("result.json")
            guard fm.fileExists(atPath: result.path),
                  (try? JSONDecoder().decode(CandidateResult.self, from: Data(contentsOf: result))) != nil else { continue }
            if record.expiresAtUnix <= unixNow() {
                throw DynoCapError(
                    "candidate result retention expired: \(record.name ?? record.id)",
                    code: .notFound,
                    recovery: "Results are kept for 7 days from candidate creation and are not renewed by comparison or export. "
                        + "Capture a new baseline to evaluate the candidate again.")
            }
            return record
        }
        throw DynoCapError(
            "candidate result not found: \(target)", code: .notFound,
            recovery: "Run dynocap ls to find a retained candidate. Comparison reads published results and does not boot a guest.")
    }
}

public func formatCandidateComparison(_ comparison: CandidateComparison, output: CLIOutput, style: CLIStyle = .plain) throws -> String {
    if output == .json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (String(data: try encoder.encode(comparison), encoding: .utf8) ?? "") + "\n"
    }
    let header = ["NAME", "OUTCOME", "EXIT", "DURATION", "SENSITIVE"]
    let rows = comparison.candidates.map { candidate in
        let sensitive = candidate.sensitivePaths.map(\.path).joined(separator: ", ")
        return [candidate.name, candidate.outcome, candidate.exitCode.map(String.init) ?? "-", "\(candidate.durationMS)ms", sensitive.isEmpty ? "-" : sensitive]
    }
    let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
    let lines = ([header] + rows).map { row in
        row.enumerated().map { column, value in
            let padding = column == header.count - 1 ? 0 : max(0, widths[column] - value.count)
            return value + String(repeating: " ", count: padding)
        }.joined(separator: "  ")
    }
    var text = lines.joined(separator: "\n")
    if let export = comparison.export {
        let warnings = sensitiveWarning(export.sensitivePaths, style: style)
        text += "\n\nSelected \(export.name) (\(export.id)).\nPatch: \(export.patch)\n"
            + "The host checkout was not modified. Apply the patch with the printed command only where you intend to.\n"
            + (warnings.isEmpty ? "" : warnings.joined(separator: "\n") + "\n")
            + "Apply: \(export.applyCommand)\n"
        return text
    }
    return text + "\n"
}

func parseCompare(_ args: [String], _ prefix: inout InvocationPrefix) throws -> CLICommand {
    var reader = OptionReader(args: args)
    var names: [String] = []
    var select: String?
    while let token = try reader.next() {
        if prefix.help || prefix.version { return .help(topic: ["compare"]) }
        switch token {
        case .separator: throw usageError("unexpected argument --")
        case .positional(let value): names.append(value)
        case .flag(let flag, let inline):
            if flag == "--select" {
                guard select == nil else { throw usageError("--select was provided twice") }
                select = try reader.value(flag, inline)
            } else if try consumeGlobal(flag, inline, reader: &reader, prefix: &prefix) {
                continue
            } else {
                throw usageError("unknown flag " + flag)
            }
        }
    }
    if prefix.help || prefix.version { return .help(topic: ["compare"]) }
    guard !names.isEmpty else { throw usageError("usage: dynocap compare NAME...") }
    if let select, !names.contains(select) { throw usageError("--select must name one of the candidates being compared") }
    var command = TaskCommand(op: "compare")
    command.argv = names
    command.name = select
    return .compare(command)
}
