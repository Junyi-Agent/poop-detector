import XCTest
@testable import PoopCore

final class LintTests: XCTestCase {
    var root = ""
    let fm = FileManager.default
    override func setUpWithError() throws { root = realPath(NSTemporaryDirectory()) + "/lint-" + UUID().uuidString }
    override func tearDown() { try? fm.removeItem(atPath: root) }
    func put(_ rel: String, _ s: String) {
        let p = root + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! s.write(toFile: p, atomically: true, encoding: .utf8)
    }
    func rules(_ list: [Finding]) -> Set<String> { Set(list.map(\.rule)) }

    func testFrontmatterFoldsBlockScalars() {
        let (f, start) = Lint.frontmatter("---\nname: pdf\ndescription: >\n  Reads PDFs.\n  Use when asked.\n---\nbody\n")!
        XCTAssertEqual(f["name"], "pdf")
        XCTAssertEqual(f["description"], "Reads PDFs. Use when asked.")
        XCTAssertEqual(start, 6)
    }

    func testSkillRules() {
        put(".claude/skills/a/SKILL.md", "---\nname: My_Skill\ndescription: I can help you <b>a lot</b>\n---\nSee scripts\\helper.py\n")
        put(".claude/skills/b/SKILL.md", "no front matter")
        put(".claude/skills/good/SKILL.md", "---\nname: processing-pdfs\ndescription: Extracts text from PDF files. Use when the user mentions PDFs.\n---\nUse pdfplumber.\n")
        let files = Lint.files(home: root)
        XCTAssertEqual(files.filter { $0.kind == .skill }.count, 3)
        let out = Lint.run(files)
        XCTAssertEqual(rules(out.filter { $0.path.contains("/a/") }),
                       ["skill-name-invalid", "skill-description-xml", "skill-description-not-third-person", "skill-windows-paths"])
        XCTAssertEqual(rules(out.filter { $0.path.contains("/b/") }), ["skill-description-missing"])
        XCTAssertTrue(out.filter { $0.path.contains("/good/") }.isEmpty)
    }

    func testMemoryRules() {
        put(".claude/CLAUDE.md", "# Rules\n" + String(repeating: "- IMPORTANT: you MUST do x\n", count: 5) + "If in doubt, use the search tool.\n@\"docs/a b.md\"\n```\nNEVER NEVER\n```\n")
        put("proj/CLAUDE.md", "- read AGENTS.md first\n")
        put("proj/AGENTS.md", "- be nice\n")
        put(".claude/projects/x/memory/MEMORY.md", String(repeating: "- line\n", count: 210))
        let out = Lint.run(Lint.files(home: root, projects: [root + "/proj/CLAUDE.md"]))
        let g = out.filter { $0.path.hasSuffix(".claude/CLAUDE.md") }
        XCTAssertEqual(rules(g), ["emphasis-caps", "over-prompting-triggers", "claudemd-import-path-broken"])
        XCTAssertEqual(g.first { $0.rule == "emphasis-caps" }?.title, "有 5 处 IMPORTANT / MUST / NEVER 这样的强调", "lines in code blocks do not count")
        let p = out.filter { $0.path.hasSuffix("proj/CLAUDE.md") }
        XCTAssertEqual(rules(p), ["agentsmd-shadowed"])
        XCTAssertEqual(p.first?.edit, .init(old: "", new: "@AGENTS.md\n"))
        XCTAssertEqual(rules(out.filter { $0.path.hasSuffix("MEMORY.md") }), ["memory-index-over-limit"])
    }

    func testReviewKeepsOnlyEditsThatApply() {
        put(".claude/CLAUDE.md", "- write clean code\n- write clean code\n- use tabs\n")
        let files = Lint.files(home: root)
        let o: [String: Any] = ["findings": [
            ["path": files[0].path, "kind": "suggestion", "title": "含糊", "why": "w", "old": "- use tabs", "new": "- indent with tabs"],
            ["path": files[0].path, "kind": "problem", "title": "重复", "why": "w", "old": "- write clean code", "new": ""],
            ["path": "/etc/hosts", "kind": "problem", "title": "x", "why": "w", "old": "", "new": ""],
        ]]
        let out = Review.decode(o, .claude, files)
        XCTAssertEqual(out.count, 2, "files we did not send are dropped")
        XCTAssertEqual(out[0].edit?.new, "- indent with tabs")
        XCTAssertEqual(out[0].line, 3)
        XCTAssertNil(out[1].edit, "text that occurs twice cannot be edited safely")
    }
}
