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
        print("\n== \(a.title)：\(r.sessions[a] ?? 0) 次会话，每次约 \(r.tokens(a)) token，其中建议卸载的占 \(r.wasted(a))")
        for u in r.units where u.agent == a {
            let last = u.lastUsed.map { $0.formatted(.iso8601.year().month().day()) } ?? "从未"
            print("  [\(u.verdict.title)] \(u.kind.title) \(u.name)  约\(u.tokens.map(String.init) ?? "?")  载入\(u.loaded) 调用\(u.uses) 最近\(last)  \(u.reason)")
            if let i = advice?.items.first(where: { $0.id == u.id }) { print("      → \(i.verdict.title)：\(i.reason)") }
        }
    }
    if let advice { print("\n\(advice.by.title)：\(advice.summary)") }
    FileHandle.standardError.write(Data(String(format: "\n统计用时 %.1fs\n", took).utf8))
default:
    print("用法: poopctl audit [--dead] | watch | doctor [--days N] [--ask claude|codex] [--home DIR] [--store DIR]")
}
