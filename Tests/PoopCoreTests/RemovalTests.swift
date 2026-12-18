import XCTest
@testable import PoopCore

final class RemovalTests: XCTestCase {
    func testJSONRemovesOnlyThatMember() throws {
        let src = "{\n  // keep me\n  \"mcpServers\": {\n    \"a\": {\"command\": \"a\"},\n    \"b\": {\"command\": \"b\"}\n  },\n  \"z\": 1\n}\n"
        let out = String(decoding: try Removal.json(Data(src.utf8), path: "/h/.claude.json", ids: ["mcp::a"]), as: UTF8.self)
        XCTAssertTrue(out.contains("// keep me"))
        XCTAssertFalse(out.contains("\"a\""))
        XCTAssertTrue(out.contains("\"b\": {\"command\": \"b\"}"))
        XCTAssertEqual(ConfigParser.jsonItems(Data(out.utf8), path: "/h/.claude.json")?.map(\.id), ["mcp::b"])
    }

    func testHookIsTakenOutOfItsGroup() throws {
        let src = #"{"hooks": {"Stop": [{"matcher": "", "hooks": [{"type": "command", "command": "x"}, {"type": "command", "command": "y"}]}], "Pre": [{"hooks": [{"type": "command", "command": "z"}]}]}, "model": "o"}"#
        let items = ConfigParser.jsonItems(Data(src.utf8), path: "/h/.claude/settings.json")!
        let x = items.first { $0.summary.contains("→ x") }!.id, z = items.first { $0.summary.contains("→ z") }!.id
        let out = try Removal.json(Data(src.utf8), path: "/h/.claude/settings.json", ids: [x, z])
        let left = ConfigParser.jsonItems(out, path: "/h/.claude/settings.json")!.filter { $0.category == .hook }
        XCTAssertEqual(left.map(\.summary), ["Stop → y"])
        XCTAssertTrue(String(decoding: out, as: UTF8.self).contains("\"model\": \"o\""))
    }

    func testPluginSwitchesAndDeletes() throws {
        let src = #"{"enabledPlugins": {"p@m": true, "q@m": true}}"#
        let path = "/h/.claude/settings.json"
        let off = try Removal.json(Data(src.utf8), path: path, ids: ["plugin:p@m"], mode: .disable)
        XCTAssertEqual(String(decoding: off, as: UTF8.self), #"{"enabledPlugins": {"p@m": false, "q@m": true}}"#)
        XCTAssertEqual(ConfigParser.jsonItems(off, path: path)?.first { $0.id == "plugin:p@m" }?.off, true)
        XCTAssertEqual(ConfigParser.jsonItems(off, path: path)?.first { $0.id == "plugin:p@m" }?.summary, "插件 p@m")
        let on = try Removal.json(off, path: path, ids: ["plugin:p@m"], mode: .enable)
        XCTAssertEqual(String(decoding: on, as: UTF8.self), src)
        let gone = try Removal.json(Data(src.utf8), path: path, ids: ["plugin:p@m"], mode: .delete)
        XCTAssertEqual(ConfigParser.jsonItems(gone, path: path)?.map(\.id), ["plugin:q@m"])
        // The plugin manager's own record goes too when deleting.
        let installed = #"{"version": 2, "plugins": {"p@m": [{"installPath": "/x"}], "q@m": []}}"#
        let left = try Removal.json(Data(installed.utf8), path: "/h/.claude/plugins/installed_plugins.json", ids: ["installed:p@m"])
        XCTAssertFalse(String(decoding: left, as: UTF8.self).contains("p@m"))
        // Claude Code's own MCP servers have no switch: only deleting is offered.
        XCTAssertThrowsError(try Removal.json(Data(#"{"mcpServers": {"a": {"command": "a"}}}"#.utf8), path: "/h/.claude.json", ids: ["mcp::a"], mode: .disable))
        XCTAssertFalse(ItemRef(path: "/h/.claude.json", item: "mcp::a").supports(.disable))
        XCTAssertTrue(ItemRef(path: "/h/.codex/config.toml", item: "mcp:a").supports(.disable))
    }

    func testTomlSwitchesAndDeletes() throws {
        let toml = "model = \"x\"\n\n[plugins.\"p@m\"]\nenabled = true\n\n[mcp_servers.a]\ncommand = \"a\"\nargs = []\n\n[mcp_servers.a.env]\nK = \"v\"\n\n[mcp_servers.b]\ncommand = \"b\"\n"
        let off = try Removal.toml(toml, ids: ["plugin:p@m", "mcp:b"], mode: .disable)
        XCTAssertEqual(off, "model = \"x\"\n\n[plugins.\"p@m\"]\nenabled = false\n\n[mcp_servers.a]\ncommand = \"a\"\nargs = []\n\n[mcp_servers.a.env]\nK = \"v\"\n\n[mcp_servers.b]\nenabled = false\ncommand = \"b\"\n")
        XCTAssertEqual(Set(ConfigParser.tomlItems(off).filter { $0.off == true }.map(\.id)), ["plugin:p@m", "mcp:b"])
        let on = try Removal.toml(off, ids: ["mcp:b"], mode: .enable)
        XCTAssertTrue(on.contains("[mcp_servers.b]\nenabled = true\n"))
        let gone = try Removal.toml(toml, ids: ["plugin:p@m", "mcp:a"])
        XCTAssertEqual(gone, "model = \"x\"\n\n[mcp_servers.b]\ncommand = \"b\"\n")
    }

    func testUnknownItemIsRefused() {
        XCTAssertThrowsError(try Removal.json(Data(#"{"mcpServers": {}}"#.utf8), path: "/h/.claude.json", ids: ["mcp::gone"]))
        XCTAssertFalse(ItemRef(path: "/h/.claude/CLAUDE.md", item: nil).removable)
        XCTAssertFalse(ItemRef(path: "/h/.claude/skills", entry: "x").supports(.disable))
    }
}

extension EngineTests {
    func testRemovalIsBackedUpQuietAndUndoable() throws {
        let (e, b) = try engine()
        let mcp = e.locate(["mcp::good", "mcp:good"], under: [home + "/.claude", home + "/.codex"])
        XCTAssertEqual(Set(mcp.map(\.path)), [home + "/.claude.json", home + "/.codex/config.toml"])
        let skill = ItemRef(path: home + "/.claude/skills", entry: "mine")
        let rec = try e.remove(mcp + [skill], title: "t")
        XCTAssertFalse(get(".claude.json")!.contains("good"))
        XCTAssertFalse(get(".codex/config.toml")!.contains("good"))
        XCTAssertTrue(get(".codex/config.toml")!.contains("trust_level"))
        XCTAssertFalse(fm.fileExists(atPath: home + "/.claude/skills/mine"))
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty, "our own removal must not be reported")
        try e.undoRemoval(rec.id)
        XCTAssertTrue(get(".claude.json")!.contains("\"good\""))
        XCTAssertEqual(get(".claude/skills/mine/SKILL.md"), "my skill")
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty)
        XCTAssertTrue(e.removals().isEmpty)
    }

    func testDisableIsQuietAndUndoable() throws {
        let (e, b) = try engine()
        let refs = e.locate(["mcp:good"], under: [home + "/.codex"])
        let rec = try e.remove(refs, title: "t", mode: .disable)
        XCTAssertTrue(get(".codex/config.toml")!.contains("enabled = false"))
        XCTAssertEqual(e.inventory().first { $0.refs.contains(refs[0]) }?.off, true)
        e.scanNow()
        XCTAssertTrue(b.snap.incidents.isEmpty, "our own switch must not be reported")
        try e.undoRemoval(rec.id)
        XCTAssertFalse(get(".codex/config.toml")!.contains("enabled = false"))
    }

    func testUndoRemovalLeavesLaterEditsAlone() throws {
        let (e, _) = try engine()
        let rec = try e.remove(e.locate(["mcp::good"], under: [home]), title: "t")
        put(".claude.json", #"{"edited": true}"#)
        XCTAssertThrowsError(try e.undoRemoval(rec.id))
        XCTAssertEqual(get(".claude.json"), #"{"edited": true}"#)
    }
}
