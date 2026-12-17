import XCTest
@testable import PoopCore

final class DoctorTests: XCTestCase {
    var home = ""
    let fm = FileManager.default
    override func setUpWithError() throws {
        home = realPath(NSTemporaryDirectory()) + "/doctor-" + UUID().uuidString
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? fm.removeItem(atPath: home) }

    func put(_ rel: String, _ s: String) {
        let p = home + "/" + rel
        try! fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! s.write(toFile: p, atomically: true, encoding: .utf8)
    }
    func json(_ o: Any) -> String { ConfigParser.canonical(o) }
    func attach(_ a: [String: Any], rendered: Bool = true) -> String {
        var d: [String: Any] = ["type": "attachment", "attachment": a]
        if rendered { d["rendered"] = [["content": "x"]] }
        return json(d)
    }
    func call(_ id: String, _ name: String, _ input: [String: Any] = [:]) -> String {
        json(["type": "assistant", "timestamp": "2026-12-01T00:00:00.000Z", "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]]] as [String: Any])
    }

    func setUpClaude(sessions: Int = 30) {
        for s in ["used", "dead"] { put(".claude/skills/\(s)/SKILL.md", "x") }
        for s in ["used", "dead"] { try! fm.setAttributes([.creationDate: Date(timeIntervalSinceNow: -90 * 86400)], ofItemAtPath: home + "/.claude/skills/\(s)") }
        put(".claude/settings.json", #"{"enabledPlugins":{"plug@m":true,"off@m":false}}"#)
        put("plug/hooks/hooks.json", #"{"hooks":{"PreToolUse":[{"hooks":[{"command":"${CLAUDE_PLUGIN_ROOT}/hooks/v.sh"}]}]}}"#)
        put(".claude/plugins/installed_plugins.json", json(["plugins": [
            "plug@m": [["installPath": home + "/plug", "installedAt": "2026-01-01T00:00:00.000Z"]], "off@m": [["installPath": home + "/off"]],
        ]]))
        put(".claude.json", #"{"mcpServers":{"My Server":{"command":"x"}}}"#)
        let listing = attach(["type": "skill_listing", "names": ["used", "dead", "plug:a", "loop"],
                              "content": "- used: U\n- dead: D, first line\n  second line\n- plug:a: A\n- loop: built in"])
        for i in 0..<sessions {
            var lines = [listing,
                         attach(["type": "mcp_instructions_delta", "addedNames": ["My Server"], "addedBlocks": ["## My Server\nhello"]]),
                         attach(["type": "hook_success", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/v.sh", "content": String(repeating: "x", count: 4000)], rendered: false),
                         attach(["type": "hook_non_blocking_error", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/v.sh"], rendered: false)]
            if i < 2 {  // the second file is a fork of the first: same call ids
                lines += [call("t1", "Skill", ["skill": "used"]), call("t2", "mcp__My_Server__go"),
                          json(["type": "user", "uuid": "u1", "message": ["content": "<command-name>/used</command-name>"]] as [String: Any]),
                          json(["type": "user", "uuid": "u2", "message": ["content": "<command-name>/clear</command-name>"]] as [String: Any]),
                          json(["type": "user", "uuid": "u3", "message": ["content": "I typed <command-name>/dead</command-name>"]] as [String: Any])]
            }
            put(".claude/projects/p/\(i).jsonl", lines.joined(separator: "\n") + "\n{broken \"name\":\"Skill\"\n")
        }
        put(".claude/projects/p/0/subagents/a.jsonl", listing + "\n" + call("t9", "Skill", ["skill": "plug:a"]) + "\n")
    }

    func testClaudeUsage() throws {
        setUpClaude()
        let r = Doctor(home: home, cachePath: home + "/cache.json").run()
        func u(_ id: String) throws -> ContextUnit { try XCTUnwrap(r.units.first { $0.id == "claude/" + id }, id) }
        XCTAssertEqual(r.sessions[.claude], 30, "subagents are not sessions")
        XCTAssertEqual(try u("skill/used").uses, 2, "one tool call and one slash command; the fork adds none")
        XCTAssertEqual(try u("skill/used").verdict, .keep)
        XCTAssertEqual(try u("skill/dead").uses, 0, "quoting a command is not running it")
        XCTAssertEqual(try u("skill/dead").verdict, .remove)
        XCTAssertEqual(try u("skill/dead").tokens, Tokens.estimate("- dead: D, first line\n  second line"))
        XCTAssertEqual(try u("mcp/My_Server").uses, 1)
        XCTAssertEqual(try u("mcp/My_Server").loaded, 30)
        let plug = try u("plugin/plug@m")
        XCTAssertEqual(plug.uses, 1, "subagent calls count")
        XCTAssertEqual(plug.tokens, Tokens.estimate("- plug:a: A"), "hook output never shown to the model costs nothing")
        XCTAssertEqual(plug.hookErrors, 30)
        XCTAssertTrue(try u("plugin/off@m").disabled)
        XCTAssertEqual(try u("host/claude").parts.map(\.name), ["loop"])
        XCTAssertLessThan(r.tokens(.claude), 100)
        XCTAssertEqual(r.tokens(.claude), r.units.filter { $0.agent == .claude && !$0.disabled }.reduce(0) { $0 + r.share($1) }, "the headline is the sum of its rows")
        // The cache must give the same answer, and must not hold conversation text.
        let again = Doctor(home: home, cachePath: home + "/cache.json").run()
        XCTAssertEqual(again.units.map(\.uses), r.units.map(\.uses))
        XCTAssertFalse(try String(contentsOfFile: home + "/cache.json", encoding: .utf8).contains("I typed"))
    }

    func testFewSessionsNeverSuggestRemoval() {
        setUpClaude(sessions: 5)
        XCTAssertFalse(Doctor(home: home).run().units.contains { $0.verdict == .remove })
    }

    func testCodex() throws {
        put(".codex/config.toml", "[mcp_servers.good]\ncommand = \"x\"\n[mcp_servers.off]\nenabled = false\n[plugins.\"wiki@llm\"]\nenabled = true\n")
        put(".codex/skills/act/SKILL.md", "x")
        let body = "## Skills\n### Skill roots\n- `r0` = `\(home)/.codex/skills`\n- `r1` = `\(home)/.codex/plugins/cache/llm/wiki/1.0/skills`\n### Available skills\n- act: Runs (file: r0/act/SKILL.md)\n- wiki:q: Asks (file: r1/q/SKILL.md)\n### How to use\n- no: (file: r0/no/SKILL.md)"
        put(".codex/sessions/2026/a.jsonl", [
            json(["type": "world_state", "payload": ["state": ["host_skills": ["body": body]]]] as [String: Any]),
            json(["type": "response_item", "payload": ["type": "custom_tool_call", "call_id": "c1", "input": "cat ~/.codex/skills/act/SKILL.md"]] as [String: Any]),
            json(["type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "McpToolCall", "id": "m1", "server": "good"]]] as [String: Any]),
        ].joined(separator: "\n"))
        let r = Doctor(home: home).run()
        XCTAssertEqual(r.units.first { $0.id == "codex/skill/act" }?.uses, 1)
        XCTAssertEqual(r.units.first { $0.id == "codex/mcp/good" }?.uses, 1)
        XCTAssertNil(r.units.first { $0.id == "codex/mcp/off" })
        XCTAssertEqual(r.units.first { $0.id == "codex/plugin/wiki@llm" }?.parts.map(\.name), ["q"])
        XCTAssertFalse(r.units.contains { $0.name == "no" })
    }

    func testAdviceIsFiltered() throws {
        setUpClaude()
        let r = Doctor(home: home).run()
        let answer: [String: Any] = ["summary": "s", "items": [
            ["id": "claude/skill/dead", "verdict": "remove", "reason": "r"], ["id": "claude/skill/invented", "verdict": "remove", "reason": "r"],
            ["id": "claude/host/claude", "verdict": "remove", "reason": "r"], ["id": "claude/skill/used", "verdict": "explode", "reason": "r"],
        ]]
        let wrapped = json(["is_error": false, "structured_output": answer] as [String: Any])
        let a = try XCTUnwrap(Advisor.decode(try XCTUnwrap(Advisor.claudeAnswer(wrapped)), .claude, r))
        XCTAssertEqual(a.items.map(\.id), ["claude/skill/dead"])
        XCTAssertNil(Advisor.claudeAnswer(#"{"is_error":true,"result":"limit"}"#))
        XCTAssertFalse(Advisor.prompt(r).contains("I typed"))
    }
}
