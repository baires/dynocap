import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

func parseCode(_ args: [String], _ prefix: inout InvocationPrefix) throws -> TaskCommand {
    var request = TaskCommand(op: "start")
    var reader = OptionReader(args: args)
    var creating = false
    while let token = try reader.next() {
        if prefix.help || prefix.version { return request }
        switch token {
        case .separator: throw usageError("unexpected argument --")
        case .positional(let project):
            guard request.projectPath == nil, !isRepositoryArgument(project) else { throw usageError("expected one local project directory") }
            creating = true
            request.projectPath = URL(fileURLWithPath: project).path
        case .flag(let flag, let inline):
            if try consumeGlobal(flag, inline, reader: &reader, prefix: &prefix) { continue }
            guard knownFlag(["code"], flag) else { throw usageError("unknown flag \(flag)") }
            let value = try reader.value(flag, inline)
            if flag == "--attach" {
                guard request.id == nil else { throw usageError("duplicate --attach") }
                try rethrowUsage { try validateVMName(value) }
                request.op = "inspect"
                request.id = value
            } else {
                creating = true
                try applyStartFlag(&request, flag, value, allowName: true)
            }
        }
    }
    if prefix.help || prefix.version { return request }
    if request.id != nil {
        guard !creating else { throw usageError("--attach cannot change an existing task or take a project") }
    } else {
        guard request.projectPath != nil else { throw usageError("expected PROJECT or --attach NAME_OR_ID") }
        request.history = request.history ?? "none"
        request.name = request.name ?? "code-" + UUID().uuidString.prefix(8).lowercased()
    }
    return request
}

extension TaskManager {
    // File requests participate in the same exclusion as exec without logging editor buffers.
    func withEditorAccess(_ id: String, command: TaskCommand, _ operation: () throws -> Data) throws -> Data {
        condition.lock()
        guard !reviewing, var record = current, record.id == id, record.phase == "running",
              record.evaluationBaseline == nil else {
            condition.unlock()
            throw DynoCapError("editor requires a running task outside review")
        }
        if let message = NetworkAdmission.rejection(network: record.network, requireOffline: command.requireOffline == true,
                                                     permitFiltered: command.permitFiltered, offlineMessage: "editor requires offline networking") {
            condition.unlock()
            throw DynoCapError(message)
        }
        if record.dependencyCacheKey != nil {
            record.dependencyCacheKey = nil
            do { try save(record) } catch { condition.unlock(); throw error }
            current = record
        }
        active += 1
        condition.unlock()
        defer {
            condition.lock()
            if current?.id == id { active -= 1 }
            condition.broadcast()
            condition.unlock()
        }
        return try operation()
    }
}

public enum CodeEditor {
    public static func run(_ command: TaskCommand, paths: DynoCapPaths) throws {
        let client = DaemonClient(socketPath: paths.socket.path)
        if command.op == "editor" {
            guard isatty(STDOUT_FILENO) == 0 else { throw DynoCapError("editor output requires a pipe") }
            var request = command
            var input = Data()
            while let chunk = try FileHandle.standardInput.read(upToCount: 64 << 10), !chunk.isEmpty {
                input.append(chunk)
                guard input.count <= 720 << 10 else { throw DynoCapError("editor request too large") }
            }
            request.editorInput = input
            try FileHandle.standardOutput.write(contentsOf: client.task(request))
            return
        }
        let fm = FileManager.default
        let app = URL(fileURLWithPath: "/Applications/Visual Studio Code.app/Contents/MacOS/Code")
        guard fm.isExecutableFile(atPath: app.path), let binary = CLIExecutable.current() else {
            throw DynoCapError("install Visual Studio Code in /Applications before opening a task")
        }
        let bundle = try JSONDecoder().decode(BundleFiles.self, from: HostTree.run("dynocap-workspace", ["vscode"]))
        try client.requireEditor()
        let task = try open(command, client: client)
        let target = task.name ?? task.id
        let cli = "dynocap" + homeFlag(paths.home)
        guard let deadline = task.sandboxExpiresAtUnix, deadline > unixNow(), task.phase == "running" else {
            throw DynoCapError("code requires a running project task", code: .invalidPhase)
        }
        let session = Session(binary: binary.path, home: paths.home.path, id: task.id, name: target,
                              network: task.network.rawValue, deadline: deadline)
        fputs("Task \(target) · \(session.network) · \(deadline - unixNow())s left. Expiry discards unexported edits.\n", stderr)
        fputs("Save and close guest terminals before running \(cli) finish \(target).\n", stderr)
        var probe = TaskCommand(op: "editor")
        probe.id = task.id
        probe.editorInput = Data(#"{"op":"stat","path":"."}"#.utf8)
        guard let data = try? client.task(probe), let info = try? JSONDecoder().decode(Probe.self, from: data), info.directory else {
            throw DynoCapError("editor access unavailable for \(target)",
                               recovery: "Check the daemon and runtime. Older runtimes need runtime prepare before creating a new task.")
        }
        // A new private profile keeps user extensions, trust decisions and credentials out of this window.
        let profile = paths.home.appendingPathComponent("editor-" + UUID().uuidString)
        try fm.createDirectory(at: profile, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: profile) }
        try bundle.install(session, at: profile)
        let process = Process()
        process.executableURL = app
        process.arguments = [
            "--new-window", "--disable-updates", "--disable-telemetry", "--skip-welcome", "--skip-release-notes",
            "--user-data-dir", profile.appendingPathComponent("data").path,
            "--extensions-dir", profile.appendingPathComponent("extensions").path,
            profile.appendingPathComponent("DynoCap.code-workspace").path,
        ]
        process.currentDirectoryURL = profile
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LANG", "LOGNAME", "TMPDIR", "__CF_USER_TEXT_ENCODING"].contains($0.key)
        }.merging(["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "VSCODE_CLI": "1"]) { _, value in value }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        fputs("Quit the separate VS Code instance (⌘Q) to remove its temporary profile. Reopen with \(cli) code --attach \(target).\n", stderr)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw DynoCapError("VS Code exited unexpectedly", recovery: "Check \(cli) inspect \(target).")
        }
    }

    private static func open(_ request: TaskCommand, client: DaemonClient) throws -> TaskDescriptor {
        if request.op == "start" {
            return try JSONDecoder().decode(TaskDescriptor.self, from: client.task(request))
        }
        let info = try JSONDecoder().decode(SandboxInspection.self, from: client.task(request))
        guard info.kind == "task", info.phase == "running", info.sandboxPhase == "running" else {
            throw DynoCapError("code requires a running project task", code: .invalidPhase)
        }
        var resolve = TaskCommand(op: "resolve")
        resolve.id = info.id
        var task = try JSONDecoder().decode(TaskDescriptor.self, from: client.task(resolve))
        task.sandboxExpiresAtUnix = info.sandboxExpiresAtUnix
        return task
    }

    private struct Probe: Decodable { let directory: Bool }

    private struct Session: Encodable {
        let binary, home, id, name, network: String
        let deadline: Int64
    }

    private struct BundleFiles: Decodable {
        let manifest, extensionJS: String

        func install(_ session: Session, at profile: URL) throws {
            let ext = profile.appendingPathComponent("extensions/dynocap.workspace-1.0.0")
            let user = profile.appendingPathComponent("data/User")
            for folder in [ext, user] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data(manifest.utf8).write(to: ext.appendingPathComponent("package.json"))
            try Data(extensionJS.utf8).write(to: ext.appendingPathComponent("extension.js"))
            try JSONEncoder().encode(session).write(to: ext.appendingPathComponent("session.json"))
            let settings: [String: Any] = [
                "security.workspace.trust.enabled": true, "security.workspace.trust.startupPrompt": "never",
                "extensions.autoUpdate": false, "extensions.autoCheckUpdates": false, "extensions.ignoreRecommendations": true,
                "telemetry.telemetryLevel": "off", "workbench.startupEditor": "none", "workbench.localHistory.enabled": false,
                "chat.disableAIFeatures": true, "git.enabled": false, "task.allowAutomaticTasks": "off",
                "terminal.integrated.shellIntegration.enabled": false, "terminal.integrated.enablePersistentSessions": false,
                // VS Code otherwise prompts to trust the whole project before opening even
                // the guest shell. Only this disposable profile permits terminals in Restricted Mode.
                "terminal.integrated.allowInUntrustedWorkspace": true,
                "terminal.integrated.cwd": "/", "terminal.integrated.inheritEnv": false,
                "terminal.integrated.defaultProfile.osx": "DynoCap",
                "terminal.integrated.profiles.osx": [
                    "zsh": NSNull(), "bash": NSNull(), "fish": NSNull(), "pwsh": NSNull(), "tmux": NSNull(),
                    "DynoCap": ["path": session.binary, "args": ["--home", session.home, "shell", session.id]]
                ],
            ]
            try JSONSerialization.data(withJSONObject: settings).write(to: user.appendingPathComponent("settings.json"))
            let folder = ["name": session.name, "uri": "vscode-vfs://\(session.id)/"]
            try JSONSerialization.data(withJSONObject: ["folders": [folder]])
                .write(to: profile.appendingPathComponent("DynoCap.code-workspace"))
        }
    }
}
