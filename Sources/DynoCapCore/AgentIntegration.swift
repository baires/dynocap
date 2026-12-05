import Foundation

public enum AgentClient: String {
    case claude, codex, gemini

    var config: String {
        switch self {
        case .claude: return ".mcp.json"
        case .codex: return ".codex/config.toml"
        case .gemini: return ".gemini/settings.json"
        }
    }
}

func parseIntegration(_ args: [String], _ prefix: inout InvocationPrefix) throws -> CLICommand {
    var client: AgentClient?
    var remove = false
    var reader = OptionReader(args: args)
    while let token = try reader.next() {
        switch token {
        case .flag(let name, let inline):
            if try consumeGlobal(name, inline, reader: &reader, prefix: &prefix) { continue }
            guard name == "--remove", inline == nil else { throw usageError("unknown flag " + name) }
            remove = true
        case .positional(let value):
            guard client == nil, let selected = AgentClient(rawValue: value) else {
                throw usageError("choose one client: claude, codex, or gemini")
            }
            client = selected
        case .separator: throw usageError("unexpected argument --")
        }
    }
    if prefix.help || prefix.version { return .help(topic: ["integrate"]) }
    guard let client else { throw usageError("choose a client: claude, codex, or gemini") }
    return .integrate(client, remove: remove)
}

public func configureAgent(_ client: AgentClient, remove: Bool, home: URL) throws -> String {
    try configureAgent(client, remove: remove, home: home, project: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                       searchPath: ProcessInfo.processInfo.environment["PATH", default: ""])
}

func configureAgent(_ client: AgentClient, remove: Bool, home: URL, project: URL, searchPath: String) throws -> String {
    let fm = FileManager.default
    let root = project.resolvingSymlinksInPath()
    let file = root.appendingPathComponent(client.config)
    let userHome = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().pathComponents
    let parts = root.pathComponents
    guard !root.path.contains(":"), !root.path.contains("$"), !home.path.contains("$"), !userHome.starts(with: parts),
          !(parts.starts(with: userHome) && parts.dropFirst(userHome.count).first?.hasPrefix(".") == true) else {
        throw DynoCapError("Choose a project directory allowed by DYNOCAP_MCP_ROOTS.")
    }
    for location in [file.deletingLastPathComponent(), file] where (try? fm.destinationOfSymbolicLink(atPath: location.path)) != nil {
        throw DynoCapError("Refusing to edit a symlink at " + location.path)
    }
    let descriptor = open(root.path, O_RDONLY)
    guard descriptor >= 0 else { throw DynoCapError("Could not open project directory.") }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw DynoCapError("Could not lock project directory.") }
    let previous: Data
    do {
        previous = try Data(contentsOf: file)
    } catch CocoaError.fileReadNoSuchFile {
        if remove { return "No project registration." }
        previous = Data()
    }
    let command = "dynocap-mcp"
    if !remove {
        let paths = searchPath.split(separator: ":")
        guard paths.contains(where: { fm.isExecutableFile(atPath: String($0) + "/" + command) }) else {
            throw DynoCapError("Missing dynocap-mcp on PATH.", recovery: "Install the matching @dynocap/mcp package and retry.")
        }
    }
    let env = ["DYNOCAP_MCP_ROOTS": root.path, "DYNOCAP_HOME": home.path]
    let entry: [String: Any] = ["command": command, "env": env]
    let updated = try client == .codex
        ? codexConfig(previous, entry: entry, remove: remove)
        : jsonConfig(previous, entry: entry, remove: remove)
    if previous != updated {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try updated.write(to: file, options: .atomic)
    }
    return remove ? "Removed project registration from " + client.config : "Registered DynoCap in " + client.config
}

private func jsonConfig(_ data: Data, entry: [String: Any], remove: Bool) throws -> Data {
    let object: Any = data.isEmpty ? [:] : try JSONSerialization.jsonObject(with: data)
    guard var config = object as? [String: Any],
          var servers = (config["mcpServers"] ?? [:]) as? [String: Any] else {
        throw DynoCapError("Expected a JSON object with an optional mcpServers object.")
    }
    if let existing = servers["dynocap"] {
        guard (existing as? NSDictionary)?.isEqual(to: entry) == true else {
            throw DynoCapError("A different dynocap registration already exists. Review it before continuing.")
        }
        if !remove { return data }
    } else if remove { return data }
    servers["dynocap"] = remove ? nil : entry
    config["mcpServers"] = servers
    return try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
}

// Keep other TOML byte-for-byte, including comments. Validate the semantic change
// before writing so quoted tables or multiline strings cannot hide a collision.
private func codexConfig(_ data: Data, entry: [String: Any], remove: Bool) throws -> Data {
    let script = #"""
    import json, sys
    request = json.load(sys.stdin)
    try:
        import tomllib
    except ImportError:
        sys.exit("Codex configuration requires Python 3.11+ on PATH.")
    text, entry, remove = request["text"], request["entry"], request["remove"]
    config = tomllib.loads(text)
    servers = config.get("mcp_servers", {})
    block = "\n[mcp_servers.dynocap]\ncommand = \"dynocap-mcp\"\n[mcp_servers.dynocap.env]\n"
    for key, value in sorted(entry["env"].items()):
        block += key + " = " + json.dumps(value, ensure_ascii=False) + "\n"
    if "dynocap" in servers:
        if servers["dynocap"] != entry:
            sys.exit("A different dynocap registration already exists.")
        if remove:
            if text.count(block) != 1:
                sys.exit("Review and remove the edited dynocap table manually.")
            text = text.replace(block, "", 1)
            del servers["dynocap"]
    elif not remove:
        text += block
        config.setdefault("mcp_servers", {})["dynocap"] = entry
    result = tomllib.loads(text)
    if not servers and "mcp_servers" not in result:
        config.pop("mcp_servers", None)
    if result != config:
        sys.exit("The edit would change unrelated Codex settings.")
    sys.stdout.buffer.write(text.encode())
    """#
    guard let input = String(data: data, encoding: .utf8) else { throw DynoCapError("Expected UTF-8 Codex configuration.") }
    let process = Process()
    let stdin = Pipe(), stdout = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-I", "-c", script]
    process.standardInput = stdin
    process.standardOutput = stdout
    let payload = try JSONSerialization.data(withJSONObject: ["text": input, "entry": entry, "remove": remove])
    try process.run()
    stdin.fileHandleForWriting.write(payload)
    try stdin.fileHandleForWriting.close()
    let updated = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw DynoCapError("Could not update Codex configuration.", recovery: "Check Python 3.11+ and the project's .codex/config.toml.")
    }
    return updated
}
