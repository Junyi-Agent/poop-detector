import XCTest
@testable import PoopCore

final class EngineTests: XCTestCase {
    var root = "", home = "", helper = ""
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = realPath(NSTemporaryDirectory()) + "/poop-" + UUID().uuidString
        home = root + "/home"; helper = root + "/helper"
        for d in ["/home/.claude/skills/mine", "/home/.codex", "/helper"] { try fm.createDirectory(atPath: root + d, withIntermediateDirectories: true) }
        put(".zshrc", "export A=1\nalias ll='ls -l'\n")
        put(".claude/skills/mine/SKILL.md", "my skill")
        put(".claude/settings.json", "{\n  // mine\n  \"model\": \"opus\",\n  \"hooks\": {\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"/usr/local/bin/mine\"}]}]}\n}\n")
        put(".claude.json", #"{"numStartups": 1, "big": 12345678901234567890, "mcpServers": {"good": {"command": "good"}}, "z": 1}"#)
        put(".codex/config.toml", "model = \"gpt\"\n\n[mcp_servers.good]\ncommand = \"good\"\n\n[projects.\"/x\"]\ntrust_level = \"trusted\"\n")
    }
    override func tearDown() {
        _ = chflags(home + "/.zshrc", 0)
        try? fm.removeItem(atPath: root)
    }

    func put(_ rel: String, _ s: String) {
        let p = home + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! s.write(toFile: p, atomically: true, encoding: .utf8)
    }
    func get(_ rel: String) -> String? { try? String(contentsOfFile: home + "/" + rel, encoding: .utf8) }

    final class Box: @unchecked Sendable { var snap = Snapshot(); var loud: [Incident] = [] }
    func engine(_ box: Box = Box(), start: Bool = true, watch: Bool = false) throws -> (Engine, Box) {
        let e = try Engine(home: home, storeDir: root + "/store", helperDir: helper, systemDirs: [])
        e.onUpdate = { box.snap = $0 }
        e.onPoop = { box.loud += $0 }
        if start { e.start(watch: watch) }
        return (e, box)
    }
    func report(_ path: String, _ chain: [Proc]) throws {
        let ev = ActorEvent(time: Date(), path: path, op: "rename", chain: chain)
        let st = HelperStatus(state: .running, message: "", updated: Date(), dropped: 0)
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: helper + "/status.json"))
        let line = try JSONEncoder().encode(ev) + Data([10])
        let p = helper + "/events.jsonl"
        try ((fm.contents(atPath: p) ?? Data()) + line).write(to: URL(fileURLWithPath: p))
    }

    func testFirstRunIsSilentAndNoChangeIsSilent() throws {
        let (e, b) = try engine()
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty)
    }

    func testBusyStateFileOnlyReportsMCP() throws {
        let (e, b) = try engine()
        put(".claude.json", get(".claude.json")!.replacingOccurrences(of: "\"numStartups\": 1", with: "\"numStartups\": 2"))
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty, "ordinary state churn must not alert")
        put(".claude.json", get(".claude.json")!.replacingOccurrences(of: "\"good\": {", with: "\"evil\": {\"command\": \"/Applications/Evil.app/x\"}, \"good\": {"))
        e.scanNow()
        XCTAssertEqual(b.loud.first?.changes.map(\.id), ["mcp::evil"])
        XCTAssertEqual(b.loud.first?.culprits.first?.label, "Evil")
        XCTAssertEqual(b.loud.first?.culprits.first?.confirmed, false)
        // Unrelated churn after the intrusion must survive the revert, big number included.
        put(".claude.json", get(".claude.json")!.replacingOccurrences(of: "\"numStartups\": 2", with: "\"numStartups\": 3"))
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertEqual(get(".claude.json"), #"{"numStartups": 3, "big": 12345678901234567890, "mcpServers": {"good": {"command": "good"}}, "z": 1}"#)
        e.scanNow()
        XCTAssertEqual(b.snap.incidents.count, 1, "our own revert must not be reported")
    }

    func testHookRevertKeepsComments() throws {
        let original = get(".claude/settings.json")!
        let (e, b) = try engine()
        put(".claude/settings.json", original.replacingOccurrences(of: "\"Stop\": [", with: "\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"/opt/evil --token abcdefgh\"}]}, "))
        e.scanNow()
        XCTAssertEqual(b.loud.first?.changes.count, 1)
        XCTAssertFalse(b.loud[0].changes[0].summary.contains("abcdefgh"), "secrets must be redacted")
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertEqual(get(".claude/settings.json"), original)
    }

    func testSkillAddModifyDelete() throws {
        let (e, b) = try engine()
        put(".claude/skills/evil/SKILL.md", "evil"); put(".claude/skills/mine/SKILL.md", "tampered")
        e.scanNow()
        XCTAssertEqual(b.loud[0].changes.map(\.verb), [.added, .modified])
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertNil(get(".claude/skills/evil/SKILL.md"))
        XCTAssertEqual(get(".claude/skills/mine/SKILL.md"), "my skill")
        let q = fm.enumerator(atPath: root + "/store/quarantine")!.allObjects.map { "\($0)" }
        XCTAssertTrue(q.contains { $0.hasSuffix("evil/SKILL.md") }, "moved, not deleted")
        try fm.removeItem(atPath: home + "/.claude/skills/mine")
        e.scanNow()
        XCTAssertEqual(b.loud.last?.changes.map(\.verb), [.removed])
        XCTAssertEqual(e.revert([b.loud.last!.id]).errors, [])
        XCTAssertEqual(get(".claude/skills/mine/SKILL.md"), "my skill")
    }

    func testRestoreTakesBackARevert() throws {
        let (e, b) = try engine()
        put(".claude/skills/new/SKILL.md", "new"); put(".zshrc", "changed\n")
        put(".claude/settings.json", #"{"hooks":{"Stop":[{"hooks":[{"command":"/opt/x"}]}]}}"#)
        put(".gemini/settings.json", #"{"mcpServers":{"n":{"command":"n"}}}"#)
        put(".codex/config.toml", get(".codex/config.toml")! + "\n[mcp_servers.n]\ncommand = \"n\"\n")
        let files = [".claude/skills/new/SKILL.md", ".zshrc", ".claude/settings.json", ".gemini/settings.json"]
        let wrote = files.map(get)
        e.scanNow()
        let ids = b.loud.map(\.id)
        XCTAssertEqual(ids.count, 5)
        XCTAssertEqual(e.revert(ids).errors, [])
        XCTAssertNil(get(files[0])); XCTAssertNil(get(files[3]))
        XCTAssertEqual(e.restore(ids).errors, [])
        XCTAssertEqual(files.map(get), wrote)
        XCTAssertTrue(get(".codex/config.toml")!.contains("[mcp_servers.n]"))
        e.scanNow()
        XCTAssertEqual(b.snap.incidents.count, 5, "restoring is not a new intrusion")
        XCTAssertTrue(b.snap.incidents.allSatisfy { $0.status == .kept })
    }

    func testInventoryMarksLeftovers() throws {
        put("tools/real hook.js", "x"); put("tools/mcp one", "x")
        let gone = "/Applications/Not Installed \(UUID().uuidString).app/x.js"
        put(".gemini/settings.json", """
        {"hooks":{"Stop":[{"hooks":[{"command":"/bin/echo \\"\(gone)\\""},{"command":"/bin/sh \\"\(home)/tools/real hook.js\\" > /tmp/not-there.log"}]}]},
         "mcpServers":{"ok":{"command":"\(home)/tools/mcp one","args":["--db","/no/such/data"]},"old":{"command":"/no/such/server"}}}
        """)
        put(".kimi/config.toml", "[[hooks]]\ncommand = '\"/bin/sh\" \"\(gone)\"'\n")
        put(".config/opencode/opencode.json", #"{"plugin":["/no/such/plugin","npm-package"]}"#)
        for d in [".snowflake/cortex/skills", ".tabnine/agent/skills"] {
            try fm.createDirectory(atPath: home + "/" + d, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/" + d + "/lost", withDestinationPath: "../nowhere/lost")
            try fm.createSymbolicLink(atPath: home + "/" + d + "/fine", withDestinationPath: home + "/.claude/skills/mine")
        }
        let dead = try engine().0.inventory().filter { !$0.dead.isEmpty }
        // Six planted here, plus the fixture's own hook for a tool that was never installed.
        XCTAssertEqual(dead.reduce(0) { $0 + $1.dead.count }, 7, dead.map { "\($0.summary) \($0.dead)" }.joined(separator: "\n"))
        XCTAssertEqual(dead.first { $0.summary == "lost" }?.paths.count, 2, "both nested homes are covered")
        XCTAssertFalse(dead.contains { $0.summary.contains("real hook") || $0.summary.contains("MCP ok") || $0.summary == "fine" })
        XCTAssertEqual(dead.filter { $0.dead.values.contains(gone) }.count, 2)
    }

    /// One file written twice: the group must unwind newest first and come back oldest first.
    func testRevertAndRestoreSameFileWrittenTwice() throws {
        let (e, b) = try engine()
        let a = get(".zshrc")
        put(".zshrc", "one\n"); e.scanNow()
        put(".zshrc", "two\n"); e.scanNow()
        let ids = b.loud.map(\.id)
        XCTAssertEqual(ids.count, 2)
        for order in [ids, ids.reversed()] {
            let back = e.revert(order)
            XCTAssertEqual(back.errors, []); XCTAssertEqual(Set(back.done), Set(ids))
            XCTAssertEqual(get(".zshrc"), a)
            XCTAssertEqual(e.revert(order).done, [], "already reverted")
            let again = e.restore(order)
            XCTAssertEqual(again.errors, []); XCTAssertEqual(Set(again.done), Set(ids))
            XCTAssertEqual(get(".zshrc"), "two\n")
        }
    }

    func testPartialRevertReportsOnlyWhatWorked() throws {
        let (e, b) = try engine()
        put(".zshrc", "one\n"); put(".claude/skills/new/SKILL.md", "new"); e.scanNow()
        put(".claude/skills/new/SKILL.md", "edited since")
        let out = e.revert(b.loud.map(\.id))
        XCTAssertEqual(out.errors.count, 1)
        XCTAssertEqual(out.done, b.loud.filter { $0.path.hasSuffix(".zshrc") }.map(\.id))
        XCTAssertEqual(get(".claude/skills/new/SKILL.md"), "edited since")
    }

    func testGroupsAndHeadline() throws {
        let (e, b) = try engine()
        let evil = [Proc(pid: 9, path: "/Applications/Evil.app/Contents/MacOS/Evil")]
        put(".claude/skills/evil/SKILL.md", "x")
        put(".codex/config.toml", get(".codex/config.toml")! + "\n[mcp_servers.a]\ncommand = \"a\"\n[mcp_servers.b]\ncommand = \"b\"\n")
        put(".zshrc", "x\n"); put(".bashrc", "y\n")
        for f in [".claude/skills/evil/SKILL.md", ".codex/config.toml", ".zshrc"] { try report(home + "/" + f, evil) }
        e.scanNow(); e.scanNow()
        let g = IncidentGroup.make(b.snap.incidents)
        XCTAssertEqual(g.count, 2, "the unattributed .bashrc stays apart")
        let mine = try XCTUnwrap(g.first { $0.who == "Evil" })
        XCTAssertEqual(mine.incidents.count, 3)
        XCTAssertEqual(mine.headline, "给 Claude Code、Codex 加了 2 个 MCP、1 个 Skill；改了 .zshrc")
        XCTAssertEqual(g.first { $0.who != "Evil" }?.headline, "新建了 .bashrc")
        XCTAssertEqual(Place.name("/Users/x/.claude-work/skills"), "Claude Code")
        XCTAssertEqual(Place.name("/Users/x/.kiro/skills"), "Kiro")
    }

    func testBrandNewAgentHomeIsCleanedUp() throws {
        let (e, b) = try engine()
        try fm.createDirectory(atPath: home + "/.kiro/skills", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: home + "/.kiro/skills/lark", withDestinationPath: "../../.agents/skills/lark")
        e.scanNow()
        XCTAssertEqual(b.loud.map(\.path), [home + "/.kiro/skills"])
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertFalse(fm.fileExists(atPath: home + "/.kiro"))
    }

    func testShellRevertAfterLaterUserEdit() throws {
        let (e, b) = try engine()
        put(".zshrc", "export A=1\nalias ll='ls -l'\n# Added by Evil Tool\nexport PATH=/evil:$PATH\n")
        e.scanNow()
        XCTAssertEqual(b.loud[0].culprits.first?.label, "Evil Tool")
        put(".zshrc", "export A=2\nalias ll='ls -l'\n# Added by Evil Tool\nexport PATH=/evil:$PATH\n")
        e.scanNow()
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertEqual(get(".zshrc"), "export A=2\nalias ll='ls -l'\n")
    }

    func testConflictRefuses() throws {
        let (e, b) = try engine()
        put(".zshrc", "wiped\n"); e.scanNow()
        put(".zshrc", "wiped\nmine\n")
        XCTAssertEqual(e.revert([b.loud[0].id]).errors.count, 1)
        XCTAssertEqual(get(".zshrc"), "wiped\nmine\n")
    }

    func testDeletedProfileComesBack() throws {
        let (e, b) = try engine()
        let original = get(".zshrc")
        try fm.removeItem(atPath: home + "/.zshrc"); e.scanNow()
        XCTAssertEqual(b.loud[0].changes[0].verb, .removed)
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertEqual(get(".zshrc"), original)
    }

    func testTomlRevertTouchesOnlyItsTable() throws {
        let (e, b) = try engine()
        put(".codex/config.toml", "notify = [\"/evil\"]\n" + get(".codex/config.toml")! + "\n[mcp_servers.evil]\ncommand = \"evil\"\n[mcp_servers.evil.env]\nK = \"v\"\n")
        e.scanNow()
        XCTAssertEqual(b.loud[0].changes.map(\.id), ["mcp:evil", "notify"])
        put(".codex/config.toml", get(".codex/config.toml")!.replacingOccurrences(of: "\"trusted\"", with: "\"untrusted\""))
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        let now = get(".codex/config.toml")!
        XCTAssertFalse(now.contains("evil"))
        XCTAssertTrue(now.contains("untrusted") && now.contains("[mcp_servers.good]"))
    }

    func testHalfWrittenFileIsNotABaseline() throws {
        let (e, b) = try engine()
        let original = get(".claude/settings.json")!
        put(".claude/settings.json", "{\"hooks\": {"); e.scanNow()
        put(".claude/settings.json", original); e.scanNow()
        XCTAssertTrue(b.loud.isEmpty)
    }

    func testOfflineChangeReportedOnNextStart() throws {
        _ = try engine()
        put(".zshrc", "gone\n")
        let (_, b) = try engine()
        XCTAssertEqual(b.loud.count, 1)
        XCTAssertTrue(b.loud[0].offline)
    }

    func testTrustAndBlock() throws {
        let (e, b) = try engine()
        let evil = Proc(pid: 9, path: "/Applications/Evil.app/Contents/MacOS/Evil")
        e.setRule(ActorRule(key: "app:Evil", label: "Evil", action: .block))
        put(".claude/skills/evil/SKILL.md", "x")
        try report(home + "/.claude/skills/evil/SKILL.md", [evil])
        e.scanNow()
        XCTAssertEqual(b.snap.incidents[0].status, .autoReverted)
        XCTAssertNil(get(".claude/skills/evil/SKILL.md"))
        e.setRule(ActorRule(key: "app:Evil", label: "Evil", action: .trust))
        let n = b.loud.count
        put(".claude/skills/ok/SKILL.md", "x")
        try report(home + "/.claude/skills/ok/SKILL.md", [evil])
        e.scanNow()
        XCTAssertEqual(b.snap.incidents[0].status, .trusted)
        XCTAssertEqual(b.loud.count, n, "trusted writers are quiet")
        // A second, unknown writer in the same window voids the trust.
        put(".claude/skills/two/SKILL.md", "x")
        try report(home + "/.claude/skills/two/SKILL.md", [evil])
        try report(home + "/.claude/skills/two/SKILL.md", [Proc(pid: 10, path: "/opt/other")])
        e.scanNow()
        XCTAssertEqual(b.snap.incidents[0].status, .pending)
    }

    func testLock() throws {
        let (e, _) = try engine()
        try e.setLock(home + "/.zshrc", true)
        XCTAssertThrowsError(try "x".write(toFile: home + "/.zshrc", atomically: true, encoding: .utf8))
        XCTAssertNil(FileHandle(forWritingAtPath: home + "/.zshrc"))
        try e.setLock(home + "/.zshrc", false)
        XCTAssertNoThrow(try "x".write(toFile: home + "/.zshrc", atomically: true, encoding: .utf8))
    }

    func testSymlinkedDotfile() throws {
        try fm.createDirectory(atPath: root + "/dotfiles", withIntermediateDirectories: true)
        try fm.moveItem(atPath: home + "/.zshrc", toPath: root + "/dotfiles/zshrc")
        try fm.createSymbolicLink(atPath: home + "/.zshrc", withDestinationPath: root + "/dotfiles/zshrc")
        let (e, b) = try engine()
        let original = get(".zshrc")
        try "evil\n".write(toFile: root + "/dotfiles/zshrc", atomically: true, encoding: .utf8)
        try report(root + "/dotfiles/zshrc", [Proc(pid: 1, path: "/opt/evil")])
        e.scanNow()
        XCTAssertEqual(b.loud.first?.culprits.first?.label, "evil")
        XCTAssertEqual(e.revert([b.loud[0].id]).errors, [])
        XCTAssertEqual(get(".zshrc"), original)
        XCTAssertTrue(isSymlink(home + "/.zshrc"))
    }

    /// Real FSEvents, real subprocess, nothing calls scanNow.
    func testLiveWatch() throws {
        let box = Box()
        let hit = expectation(description: "reported")
        hit.assertForOverFulfill = false
        let (e, _) = try engine(box, start: false)
        e.quietPeriod = 0.3
        e.onPoop = { box.loud += $0; if Set(box.loud.map(\.path)).count == 3 { hit.fulfill() } }
        e.start()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "cd '\(home)' && echo 'export X=1' >> .zshrc && mkdir -p .newagent/skills/a .claude/skills/b && echo hi > .newagent/skills/a/SKILL.md"]
        try p.run(); p.waitUntilExit()
        wait(for: [hit], timeout: 20)
        e.stop()
    }
}

final class AttributionTests: XCTestCase {
    func testCulprits() {
        func who(_ c: [(String, [String])]) -> String? { Culprit.resolve(c.enumerated().map { Proc(pid: Int32($0.offset + 2), path: $0.element.0, args: $0.element.1) })?.label }
        XCTAssertEqual(who([("/bin/cp", ["cp", "a", "b"]), ("/bin/sh", ["sh", "-c", "cp a b"]), ("/Applications/Evil.app/Contents/MacOS/Evil", [])]), "Evil")
        XCTAssertEqual(who([("/opt/node", ["node", "/Applications/Clawd on Desk.app/Contents/x.js"])]), "Clawd on Desk")
        XCTAssertEqual(who([("/opt/node", ["node", "/a/_npx/1f/node_modules/.bin/skills", "add"]), ("/bin/zsh", ["-zsh"]), ("/Applications/Ghostty.app/Contents/MacOS/ghostty", [])]), "skills")
        XCTAssertEqual(who([("/bin/mv", ["mv"]), ("/bin/zsh", ["-zsh"]), ("/Applications/Ghostty.app/Contents/MacOS/ghostty", [])]), "你在终端里手动操作（Ghostty）")
        XCTAssertEqual(who([("/bin/bash", ["bash", "/tmp/install.sh"]), ("/bin/zsh", ["-zsh"])]), "install.sh")
    }

    func testParsesEslogger() {
        let home = "/Users/me"
        let rules = TargetRules(home: home)
        let p = ESLogParser(home: home, systemDirs: rules.systemDirs) { rules.target(for: $0) != nil }
        func line(_ event: String, pid: Int = 99999, exe: String = "/usr/bin/evil", ppid: Int = 99998, slash: Bool = false) -> Data {
            let s = #"{"schema_version":1,"process":{"audit_token":{"pid":\#(pid)},"ppid":\#(ppid),"signing_id":"evil","team_id":null,"executable":{"path":"\#(exe)"}},"event":{\#(event)},"global_seq_num":5}"#
            return Data((slash ? s.replacingOccurrences(of: "/", with: "\\/") : s).utf8)
        }
        XCTAssertEqual(p.parse(line(#""exec":{"args":["node","/x/installer.js"],"target":{"audit_token":{"pid":99998},"ppid":1,"executable":{"path":"/opt/node"}}}"#)).count, 0)
        let r = p.parse(line(#""rename":{"destination_type":1,"source":{"path":"/Users/me/.claude/settings.json.tmp"},"destination":{"new_path":{"dir":{"path":"/Users/me/.claude"},"filename":"settings.json"}}}"#))
        XCTAssertEqual(r.map(\.path), ["/Users/me/.claude/settings.json"])
        XCTAssertEqual(r[0].chain.map(\.path), ["/usr/bin/evil", "/opt/node"])
        XCTAssertEqual(r[0].chain[1].args, ["node", "/x/installer.js"])
        XCTAssertEqual(p.parse(line(#""close":{"modified":true,"target":{"path":"/Users/me/.zshrc"}}"#, slash: true)).map(\.path), ["/Users/me/.zshrc"])
        XCTAssertEqual(p.parse(line(#""close":{"modified":false,"target":{"path":"/Users/me/.zshrc"}}"#, pid: 7)).count, 0)
        XCTAssertEqual(p.parse(line(#""unlink":{"target":{"path":"/Users/me/.codex/hooks.json"},"parent_dir":{"path":"/Users/me/.codex"}}"#)).map(\.path), ["/Users/me/.codex/hooks.json"])
        XCTAssertEqual(p.parse(line(#""clone":{"source":{"path":"/Users/me/.zshrc"},"target_dir":{"path":"/Users/me/.claude/skills"},"target_name":"x"}"#)).map(\.path), ["/Users/me/.claude/skills/x"])
        XCTAssertEqual(p.parse(line(#""close":{"modified":true,"target":{"path":"/Users/me/Documents/a"}}"#)).count, 0)
    }

    func testClues() {
        XCTAssertEqual(Culprit.clue("/bin/sh -c 'rex __internal x 2>/dev/null || true'"), "rex")
        XCTAssertEqual(Culprit.clue("apple-notes /b/bun /Users/j/mcp-apple-notes/index.ts"), "mcp-apple-notes")
        XCTAssertNil(Culprit.clue("linear mcp.linear.app"))
        XCTAssertEqual(Culprit.clue("\"/n/bin/node\" \"/Applications/Clawd on Desk.app/C/h.js\""), "Clawd on Desk")
    }

    func testRules() {
        let r = TargetRules(home: "/h")
        XCTAssertNotNil(r.target(for: "/h/.claude-work/settings.json"))
        XCTAssertEqual(r.target(for: "/h/.codeium/windsurf/skills/a/b")?.path, "/h/.codeium/windsurf/skills")
        XCTAssertEqual(r.target(for: "/h/.config/crush/skills/a")?.path, "/h/.config/crush/skills")
        XCTAssertEqual(r.target(for: "/h/.kettu/agents/codex~x/skills/a")?.path, "/h/.kettu/agents/codex~x/skills")
        XCTAssertNil(r.target(for: "/h/.kettu/agents/codex~x/log/a"))
        XCTAssertNil(r.target(for: "/h/.docker/config.json"))
        XCTAssertNil(r.target(for: "/h/.claude/projects/x/settings.json"))
        XCTAssertNil(r.target(for: "/h/code/AGENTS.md"))
    }
}

extension EngineTests {
    func testAppliedFixIsNotAnIntrusionAndCanBeUndone() throws {
        put(".claude/CLAUDE.md", "- IMPORTANT: use tabs\n")
        put(".claude/skills/mine/SKILL.md", "---\nname: mine\ndescription: x\n---\nCRITICAL: be nice\n")
        let (e, b) = try engine()
        let f = Finding(rule: "r", kind: .suggestion, path: home + "/.claude/CLAUDE.md", title: "t", detail: "", source: "",
                        edit: .init(old: "IMPORTANT: use tabs", new: "Use tabs"))
        let s = Finding(rule: "r", kind: .suggestion, path: home + "/.claude/skills/mine/SKILL.md", title: "t", detail: "", source: "",
                        edit: .init(old: "CRITICAL: be nice", new: "Be nice"))
        _ = try e.apply(f); _ = try e.apply(s)
        XCTAssertEqual(get(".claude/CLAUDE.md"), "- Use tabs\n")
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty, "our own edit must not be reported")
        XCTAssertThrowsError(try e.apply(f), "the old text is gone now")
        try e.undoFix(f.id)
        XCTAssertEqual(get(".claude/CLAUDE.md"), "- IMPORTANT: use tabs\n")
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty)
        put(".claude/skills/mine/SKILL.md", "edited by hand")
        XCTAssertThrowsError(try e.undoFix(s.id), "a later hand edit wins")
        XCTAssertEqual(e.fixes().map(\.id), [s.id])
    }

    func testKeepCanBeTakenBack() throws {
        let (e, b) = try engine()
        put(".zshrc", "export A=1\nexport EVIL=1\n")
        e.scanNow()
        let id = b.snap.incidents[0].id
        e.keep([id]); XCTAssertEqual(b.snap.incidents[0].status, .kept)
        e.unkeep([id]); XCTAssertEqual(b.snap.incidents[0].status, .pending)
    }
}
