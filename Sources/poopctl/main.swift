// Command line front end: read-only audit, or watch from a terminal.
import Foundation
import PoopCore

let args = CommandLine.arguments
func opt(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
let home = opt("--home") ?? NSHomeDirectory()
let temp = opt("--store") == nil
let storeDir = opt("--store") ?? NSTemporaryDirectory() + "poopctl-" + UUID().uuidString

switch args.dropFirst().first {
case "audit":
    let t0 = Date()
    let e = try Engine(home: home, storeDir: storeDir)
    e.start(watch: false)
    var last: PoopCore.Category?
    let all = e.inventory()
    for g in all where !args.contains("--dead") || !g.dead.isEmpty {
        if g.category != last { print("\n== \(g.category.title)"); last = g.category }
        let place = g.paths.count == 1 ? g.paths[0].replacingOccurrences(of: home, with: "~") : "\(g.paths.count) 处"
        print("  \(g.summary)  [\(place)]" + (g.source.map { "  来源: \($0)" } ?? "")
            + (g.dead.isEmpty ? "" : "  失效\(g.dead.count < g.paths.count ? " \(g.dead.count) 处" : "")，找不到 \(g.dead.values.sorted()[0].replacingOccurrences(of: home, with: "~"))"))
    }
    print("\n失效：\(all.filter { !$0.dead.isEmpty }.count) 项，共 \(all.reduce(0) { $0 + $1.dead.count }) 处")
    FileHandle.standardError.write(Data(String(format: "\n用时 %.2fs\n", Date().timeIntervalSince(t0)).utf8))
    if temp { try? FileManager.default.removeItem(atPath: storeDir) }
case "watch":
    setvbuf(stdout, nil, _IOLBF, 0)
    let e = try Engine(home: home, storeDir: storeDir, helperDir: opt("--helper-dir") ?? HelperPaths.dir)
    e.onPoop = { list in
        for i in list {
            print("💩 \(i.who) 动了 \(i.path)\(i.offline ? "（离线期间）" : "")")
            for c in i.changes.prefix(8) { print("   \(c.verb.title) \(c.category.title): \(c.summary)") }
            if i.changes.count > 8 { print("   …共 \(i.changes.count) 项") }
        }
    }
    e.start()
    print("监控中，Ctrl-C 退出")
    dispatchMain()
case "lint":
    // Project memory files come from past sessions, the same ones 上下文 counts.
    let r = Doctor(home: home, cachePath: opt("--cache")).run(days: 30)
    let projects = r.units.filter { $0.kind == .prompt }.flatMap { u in [u.path].compactMap { $0 } + u.parts.map(\.name) }
        .map { $0.hasPrefix("~/") ? home + $0.dropFirst(1) : $0 }.filter { $0.hasPrefix("/") }
    let files = Lint.files(home: home, projects: projects)
    var found = Lint.run(files)
    if let a = opt("--deep").flatMap(AgentKind.init) {
        let plan = Review.plan(files)
        FileHandle.standardError.write(Data("让 \(a.title) 检查 \(plan.files.count) 个文件，约 \(plan.tokens) token…\n".utf8))
        do { found += try Review.run(a, plan) } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)) }
    }
    print("检查了 \(files.count) 个文件：\(found.filter { $0.kind == .problem }.count) 个问题，\(found.filter { $0.kind == .suggestion }.count) 条建议")
    for (path, list) in Dictionary(grouping: found, by: \.path).sorted(by: { $0.key < $1.key }) {
        print("\n== \(path.replacingOccurrences(of: home, with: "~"))")
        for f in list {
            print("  [\(f.kind == .problem ? "问题" : "建议")] \(f.title)\(f.line.map { "（第 \($0) 行）" } ?? "")\(f.by.map { " · \($0)" } ?? "")")
            print("      \(f.detail)")
            for q in f.quote.prefix(3) { print("      > \(q.prefix(100))") }
            if let e = f.edit { print("      可直接修改：\(e.old.isEmpty ? "在末尾加上" : "把「\(e.old.prefix(60))」改成") 「\(e.new.prefix(60))」") }
        }
    }
case "doctor":
    let t0 = Date()
    let r = Doctor(home: home, cachePath: opt("--cache")).run(days: opt("--days").flatMap(Int.init) ?? 30)
    let took = Date().timeIntervalSince(t0)
    var advice: Advice?
    if let a = opt("--ask").flatMap(AgentKind.init) {
        do { advice = try Advisor.ask(a, about: r) } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)) }
    }
    if args.contains("--prompt") { print(Advisor.prompt(r)); break }
    if args.contains("--json"), let advice { print(String(decoding: try JSONEncoder().encode(advice), as: UTF8.self)); break }
    for a in AgentKind.allCases {
        print("\n== \(a.title)：\(r.sessions[a] ?? 0) 次会话，每次约 \(r.tokens(a)) token，其中建议移除的占 \(r.wasted(a))")
        for u in r.units where u.agent == a {
            let last = u.lastUsed.map { $0.formatted(.iso8601.year().month().day()) } ?? "从未"
            print("  [\(u.verdict.title)] \(u.kind.title) \(u.name)  约\(u.tokens.map(String.init) ?? "?")  载入\(u.loaded) 调用\(u.uses) 最近\(last)  \(u.reason)")
            if let i = advice?.items.first(where: { $0.id == u.id }) { print("      → \(i.verdict.title)：\(i.reason)") }
        }
    }
    if let advice { print("\n\(advice.by.title)：\(advice.summary)") }
    FileHandle.standardError.write(Data(String(format: "\n统计用时 %.1fs\n", took).utf8))
case "skill":
    // Who put a skill there, and where it really lives.
    guard let name = args.dropFirst(2).first(where: { !$0.hasPrefix("--") }) else { print("用法: poopctl skill <名称或路径>"); break }
    let dirs = [home + "/.claude/skills", home + "/.codex/skills", home + "/.agents/skills"]
    let paths = name.hasPrefix("/") ? [name] : dirs.map { $0 + "/" + name }.filter { FileManager.default.fileExists(atPath: $0) }
    if paths.isEmpty { print("没找到 \(name)") }
    for path in paths {
        let p = ProvenanceFinder.quick(path, home: home)
        print("\(path)")
        if let t = p.target { print("  实际文件：\(t)") }
        if !p.alsoAt.isEmpty { print("  也链接到：\(p.alsoAt.joined(separator: "、"))") }
        if let b = p.born { print("  出现时间：\(b.formatted(date: .abbreviated, time: .shortened))") }
        if let i = p.installer { print("  谁装的：\(i)。\(p.how ?? "")") }
        if let u = p.uninstall { print("  卸载方式：\(u)") }
        if p.installer == nil, let b = p.born {
            if let c = ProvenanceFinder.createdBy(path, born: b, home: home) {
                print("  谁装的：\(c.agent.title) 会话（\(c.date.formatted(date: .abbreviated, time: .shortened)) 开始\(c.cwd.map { "，在 " + $0 } ?? "")）")
                print("  命令：\(c.command)")
                print("  会话记录：\(c.file)")
            } else { print("  谁装的：不知道（会话记录里没找到）\(p.hint.map { "。" + $0 } ?? "")") }
        }
    }
default:
    print("用法: poopctl audit [--dead] | watch | lint [--deep claude|codex] | skill <名称> | doctor [--days N] [--ask claude|codex] [--home DIR] [--store DIR]")
}
