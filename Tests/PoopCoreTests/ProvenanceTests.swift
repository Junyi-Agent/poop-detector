import XCTest
@testable import PoopCore

final class ProvenanceTests: XCTestCase {
    private var home = ""
    override func setUpWithError() throws {
        home = String(cString: realpath(NSTemporaryDirectory(), nil)) + "/prov-" + UUID().uuidString
        for d in ["/.claude/skills", "/.codex/skills", "/.agents/skills", "/.claude/projects/p"] {
            try FileManager.default.createDirectory(atPath: home + d, withIntermediateDirectories: true)
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: home) }

    private func skill(_ dir: String, _ name: String, _ body: String = "---\nname: x\n---\n") throws -> String {
        let p = home + dir + "/" + name
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        try body.write(toFile: p + "/SKILL.md", atomically: true, encoding: .utf8)
        return p
    }

    func testHeaderNamesInstallerAndUninstall() throws {
        let p = try skill("/.agents/skills", "rex", "---\nname: rex\n---\n<!-- Installed by \"rex skill setup\". Remove it with \"rex skill remove\". -->\n")
        try FileManager.default.createSymbolicLink(atPath: home + "/.claude/skills/rex", withDestinationPath: p)
        let q = ProvenanceFinder.quick(home + "/.claude/skills/rex", home: home)
        XCTAssertEqual(q.installer, "rex")
        XCTAssertEqual(q.uninstall, "rex skill remove")
        XCTAssertEqual(q.target, p)
        XCTAssertEqual(q.alsoAt, [p])
    }

    func testManifestBesideTheSkills() throws {
        _ = try skill("/.codex/skills", "qa")
        try #"{"skills": ["qa", "hydra"]}"#.write(toFile: home + "/.codex/skills/.sometool-skills.json", atomically: true, encoding: .utf8)
        let q = ProvenanceFinder.quick(home + "/.codex/skills/qa", home: home)
        XCTAssertEqual(q.installer, "sometool")
        XCTAssertTrue(q.how?.contains(".sometool-skills.json") ?? false)
    }

    func testSessionThatWroteTheFolder() throws {
        let p = try skill("/.codex/skills", "chart")
        let born = try XCTUnwrap(ProvenanceFinder.birth(p))
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let t = iso.string(from: born)
        // A message quoting the path must not count; the tool call that made it does.
        let quoted = #"{"timestamp":"\#(t)","type":"message","text":"cp \#(p)/x"}"#
        let call = #"{"timestamp":"\#(t)","cwd":"/work","type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"mkdir -p \#(p) && cat > \#(p)/SKILL.md <<'EOF'\nsecret body"}}]}}"#
        try (quoted + "\n").write(toFile: home + "/.claude/projects/p/a.jsonl", atomically: true, encoding: .utf8)
        XCTAssertNil(ProvenanceFinder.createdBy(p, born: born, home: home))
        try (quoted + "\n" + call + "\n").write(toFile: home + "/.claude/projects/p/b.jsonl", atomically: true, encoding: .utf8)
        let c = try XCTUnwrap(ProvenanceFinder.createdBy(p, born: born, home: home))
        XCTAssertEqual(c.agent, .claude)
        XCTAssertEqual(c.cwd, "/work")
        XCTAssertTrue(c.command.hasPrefix("mkdir -p"))
        XCTAssertFalse(c.command.contains("secret body"))
    }

    func testCallsLongAfterItAppearedDoNotCount() throws {
        let p = try skill("/.codex/skills", "late")
        let born = try XCTUnwrap(ProvenanceFinder.birth(p))
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let call = #"{"timestamp":"\#(iso.string(from: born.addingTimeInterval(3600)))","type":"function_call","arguments":"cp a \#(p)/b"}"#
        try (call + "\n").write(toFile: home + "/.claude/projects/p/c.jsonl", atomically: true, encoding: .utf8)
        XCTAssertNil(ProvenanceFinder.createdBy(p, born: born, home: home))
    }
}
