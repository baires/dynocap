import XCTest

@testable import DynoCapCore

final class AgentIntegrationTests: XCTestCase {
    func testRegistrationRoundTripForEachClient() throws {
        let fm = FileManager.default
        let project = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: project) }
        try fm.createSymbolicLink(atPath: project.appendingPathComponent("dynocap-mcp").path, withDestinationPath: "/usr/bin/true")
        for client: AgentClient in [.claude, .codex, .gemini] {
            let file = project.appendingPathComponent(client.config)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let original = client == .codex ? "# keep\n[mcp_servers.other]\ncommand='other'\n"
                : #"{"mcpServers":{"other":{"command":"other"}},"theme":"dark"}"#
            try Data(original.utf8).write(to: file)
            func configure(remove: Bool) throws {
                _ = try configureAgent(client, remove: remove, home: project, project: project, searchPath: project.path)
            }
            try configure(remove: false)
            let registered = try String(contentsOf: file)
            XCTAssertTrue(registered.contains("DYNOCAP_MCP_ROOTS"))
            XCTAssertTrue(registered.contains(project.resolvingSymlinksInPath().path))
            try configure(remove: false)
            XCTAssertEqual(try String(contentsOf: file), registered)
            let edited = registered.replacingOccurrences(of: "dynocap-mcp", with: "custom-server")
            try Data(edited.utf8).write(to: file)
            XCTAssertThrowsError(try configure(remove: false))
            XCTAssertThrowsError(try configure(remove: true))
            XCTAssertEqual(try String(contentsOf: file), edited)
            try Data(registered.utf8).write(to: file)
            try configure(remove: true)
            let removed = try Data(contentsOf: file)
            if client == .codex {
                XCTAssertEqual(removed, Data(original.utf8))
            } else {
                let object = try JSONSerialization.jsonObject(with: removed) as? NSDictionary
                XCTAssertEqual(object, try JSONSerialization.jsonObject(with: Data(original.utf8)) as? NSDictionary)
            }
            try configure(remove: true)
            XCTAssertEqual(try Data(contentsOf: file), removed)
        }
    }
}
