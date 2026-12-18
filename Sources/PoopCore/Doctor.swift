import Foundation

/// The smallest thing that can be removed by itself: a plugin, a loose skill, an MCP server, a prompt file.
public struct ContextUnit: Codable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case plugin, skill, mcp, prompt, host
        public var title: String {
            switch self {
            case .plugin: "插件"
            case .skill: "Skill"
            case .mcp: "MCP"
            case .prompt: "提示词"
            case .host: "自带"
            }
        }
    }
    public enum Verdict: String, Codable, Sendable {
        case remove, watch, keep, none
        public var title: String {
            switch self { case .remove: "建议移除"; case .watch: "待评估"; case .keep: "保留"; case .none: "—" }
        }
    }
    public struct Part: Codable, Identifiable, Sendable {
        public var id: String
        public var kind: String
        public var name: String
        public var about: String
        public var tokens: Int
        public var uses: Int
    }

    public var id: String
    public var agent: AgentKind
    public var kind: Kind
    public var name: String
    public var tokens: Int?          // in its latest session; nil when the logs do not say
    public var loaded = 0            // sessions that carried it
    public var uses = 0              // calls, counted across subagents too
    public var usedIn = 0            // sessions that used it; can pass `loaded` when some sessions never logged their listing
    public var lastUsed: Date?
    public var hookErrors = 0
    public var parts: [Part] = []
    public var path: String?
    public var disabled = false
    public var removal: String?      // command the user can run
    public var verdict: Verdict = .none
    public var reason = ""
}

public struct DoctorReport: Codable, Sendable {
    public var made: Date
    public var days: Int
    public var sessions: [AgentKind: Int]
    public var units: [ContextUnit]

    /// Average per session of everything still switched on: exactly the sum of the rows shown.
    public func tokens(_ a: AgentKind, where keep: (ContextUnit) -> Bool = { _ in true }) -> Int {
        units.filter { $0.agent == a && !$0.disabled && keep($0) }.reduce(0) { $0 + share($1) }
    }
    /// One unit's part of that average. Units differ in how many sessions carry them, so raw sizes would overstate.
    public func share(_ u: ContextUnit) -> Int { Int((Double((u.tokens ?? 0) * u.loaded) / Double(max(sessions[u.agent] ?? 0, 1))).rounded()) }
    public func wasted(_ a: AgentKind) -> Int { tokens(a) { $0.verdict == .remove } }
}

public struct Doctor: Sendable {
    public let home: String
    public let cachePath: String?
    public init(home: String, cachePath: String? = nil) { self.home = realPath(home); self.cachePath = cachePath }

    public func run(days: Int = 30, now: Date = Date(), progress: (@Sendable (Int, Int) -> Void)? = nil) -> DoctorReport {
        let facts = SessionLibrary(home: home, cachePath: cachePath).load(since: now.addingTimeInterval(-Double(days) * 86400), progress: progress)
        var units: [ContextUnit] = [], sessions: [AgentKind: Int] = [:]
        for agent in AgentKind.allCases {
            let mine = facts.filter { $0.agent == agent }
            let main = mine.filter { !$0.isSub && !$0.parts.isEmpty }
            sessions[agent] = main.count
            units += assemble(agent, all: mine, main: main, now: now)
        }
        return DoctorReport(made: now, days: days, sessions: sessions, units: units.sorted { ($0.tokens ?? 0, $0.name) > ($1.tokens ?? 0, $1.name) })
    }

    // MARK: What is installed

    private struct Plugin { var id: String; var name: String; var enabled: Bool; var installed: Date?; var hooks: String; var servers: Set<String>; var statusLine = false }
    private struct Installed { var plugins: [Plugin] = []; var skills: [String: String] = [:]; var servers: Set<String> = [] }

    private func json(_ path: String) -> [String: Any] {
        FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0, options: .json5Allowed) as? [String: Any] } ?? [:]
    }

    private func skillDirs(_ root: String) -> [String: String] {
        var out: [String: String] = [:]
        for n in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where FileManager.default.fileExists(atPath: "\(root)/\(n)/SKILL.md") {
            out[n] = "\(root)/\(n)"
        }
        return out
    }

    private func installed(_ agent: AgentKind) -> Installed {
        var r = Installed()
        let base = home + "/." + agent.rawValue
        r.skills = skillDirs(base + "/skills")
        if agent == .claude {
            let settings = json(base + "/settings.json")
            let enabled = settings["enabledPlugins"] as? [String: Any] ?? [:]
            let statusLine = (settings["statusLine"] as? [String: Any])?["command"] as? String ?? ""
            for (id, v) in json(base + "/plugins/installed_plugins.json")["plugins"] as? [String: Any] ?? [:] {
                let e = (v as? [[String: Any]])?.last ?? [:], root = e["installPath"] as? String ?? ""
                let manifest = json(root + "/.claude-plugin/plugin.json")
                let mcp = json(root + "/.mcp.json")
                let servers = Set((manifest["mcpServers"] as? [String: Any] ?? [:]).keys).union((mcp["mcpServers"] as? [String: Any] ?? mcp).keys)
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                r.plugins.append(Plugin(
                    id: id, name: id.components(separatedBy: "@")[0], enabled: enabled[id] as? Bool ?? false,
                    installed: (e["installedAt"] as? String).flatMap { f.date(from: $0) },
                    hooks: ConfigParser.canonical(json(root + "/hooks/hooks.json")).replacingOccurrences(of: "\\/", with: "/")
                        + ConfigParser.canonical(manifest["hooks"] ?? "").replacingOccurrences(of: "\\/", with: "/"), servers: servers,
                    statusLine: statusLine.contains("/" + id.components(separatedBy: "@")[0])))
            }
            let state = json(home + "/.claude.json")
            r.servers = Set((state["mcpServers"] as? [String: Any] ?? [:]).keys)
        } else {
            r.skills.merge(skillDirs(home + "/.agents/skills")) { a, _ in a }
            let text = (try? String(contentsOfFile: base + "/config.toml", encoding: .utf8)) ?? ""
            let lines = text.components(separatedBy: "\n")
            for b in ConfigParser.tomlBlocks(lines) {
                let off = lines[b.lines].contains { $0.range(of: #"^\s*enabled\s*=\s*false"#, options: .regularExpression) != nil }
                if b.id.hasPrefix("mcp:"), !off { r.servers.insert(String(b.id.dropFirst(4))) }
                if b.id.hasPrefix("plugin:") {
                    let id = String(b.id.dropFirst(7))
                    r.plugins.append(Plugin(id: id, name: id.components(separatedBy: "@")[0], enabled: !off, installed: nil, hooks: "", servers: []))
                }
            }
        }
        // Enabled first, so name lookups prefer the copy actually in use.
        r.plugins.sort { ($0.enabled ? 0 : 1, $0.id) < ($1.enabled ? 0 : 1, $1.id) }
        return r
    }

    // MARK: Put the two together

    private func assemble(_ agent: AgentKind, all: [SessionFacts], main: [SessionFacts], now: Date) -> [ContextUnit] {
        let disk = installed(agent)
        var units: [String: ContextUnit] = [:], born: [String: Date] = [:]
        func unit(_ kind: ContextUnit.Kind, _ key: String, _ name: String) -> String {
            let id = "\(agent.rawValue)/\(kind.rawValue)/\(key)"
            if units[id] == nil { units[id] = ContextUnit(id: id, agent: agent, kind: kind, name: name) }
            return id
        }
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func created(_ p: String) -> Date? { (try? FileManager.default.attributesOfItem(atPath: p))?[.creationDate] as? Date }

        for p in disk.plugins {
            let id = unit(.plugin, p.id, p.id)
            units[id]!.disabled = !p.enabled
            units[id]!.removal = agent == .claude ? "claude plugin uninstall \(q(p.id))" : "codex plugin remove \(q(p.id))"
            born[id] = p.installed
        }
        for (n, p) in disk.skills {
            let id = unit(.skill, n, n)
            units[id]!.path = p
            units[id]!.removal = "mv \(q(p)) ~/.Trash/"
            born[id] = created(p)
        }
        for s in disk.servers {
            let id = unit(.mcp, SessionReader.normalise(s), s)
            units[id]!.removal = agent == .claude ? "claude mcp remove \(q(s)) -s user" : "codex mcp remove \(q(s))"
        }

        /// Which unit a logged part belongs to. nil: no longer installed, or not attributable.
        func owner(_ key: String, _ part: SessionFacts.Part?) -> String? {
            let kind = String(key.prefix { $0 != ":" }), name = String(key.dropFirst(kind.count + 1))
            switch kind {
            case "skill", "agent":
                if agent == .codex, let path = part?.path {
                    if let r = path.range(of: "/plugins/cache/") {
                        let bits = path[r.upperBound...].components(separatedBy: "/")
                        guard bits.count > 1 else { return nil }
                        let known = disk.plugins.first { $0.id == bits[1] + "@" + bits[0] }
                        return known.map { unit(.plugin, $0.id, $0.id) } ?? unit(.host, bits[1], bits[1])
                    }
                    if path.contains("/.system/") { return unit(.host, "codex", "Codex 自带") }
                }
                if kind == "skill", disk.skills[name] != nil { return unit(.skill, name, name) }
                if let colon = name.firstIndex(of: ":") {
                    let prefix = String(name[..<colon])
                    if let p = disk.plugins.first(where: { $0.name == prefix }) { return unit(.plugin, p.id, p.id) }
                    return unit(.host, prefix, prefix)
                }
                return unit(.host, agent.rawValue, agent.title + " 自带")
            case "mcp":
                if disk.servers.contains(where: { SessionReader.normalise($0) == name }) { return unit(.mcp, name, name) }
                // Servers from plugins are logged as plugin_<plugin>_<server>.
                if let p = disk.plugins.first(where: { name.hasPrefix("plugin_" + SessionReader.normalise($0.name) + "_") || $0.servers.contains(name) }) {
                    return unit(.plugin, p.id, p.id)
                }
                return unit(.host, "mcp-" + name, name)
            case "prompt":
                return unit(.prompt, name, short(name))
            case "hook":
                return disk.plugins.first { !name.isEmpty && $0.hooks.contains(String(ConfigParser.canonical(name).replacingOccurrences(of: "\\/", with: "/").dropFirst().dropLast())) }
                    .map { unit(.plugin, $0.id, $0.id) }
            default: return nil
            }
        }

        var owners: [String: String] = [:]
        // Newest first, so the first session to carry a unit defines its present cost.
        let isMain = all.map { !$0.isSub && !$0.parts.isEmpty }
        var loadedIn: [String: Set<Int>] = [:], usedBy: [String: Set<Int>] = [:]
        for i in all.indices.filter({ isMain[$0] }).sorted(by: { all[$0].time > all[$1].time }) {
            let s = all[i]
            var here: [String: [(String, SessionFacts.Part)]] = [:]
            for (key, part) in s.parts { if let o = owner(key, part) { owners[key] = o; here[o, default: []].append((key, part)) } }
            for (o, parts) in here {
                units[o]!.loaded += 1
                loadedIn[o, default: []].insert(i)
                if units[o]!.tokens == nil {
                    units[o]!.tokens = parts.reduce(0) { $0 + $1.1.tokens }
                    units[o]!.path = units[o]!.path ?? (units[o]!.kind == .prompt ? parts[0].1.path : nil)
                    units[o]!.parts = parts.filter { $0.1.kind != "hook" && $0.1.kind != "prompt" }.map { key, p in
                        .init(id: key, kind: p.kind, name: p.name, about: p.about ?? "", tokens: p.tokens, uses: 0)
                    }.sorted { $0.tokens > $1.tokens }
                }
            }
        }
        // Forked and resumed sessions copy old lines, so count each call once.
        var counted = Set<String>()
        for (i, s) in all.enumerated() {
            for (cmd, n) in s.hookErrors { if let o = owner("hook:" + cmd, nil) { units[o]!.hookErrors += n } }
            for use in s.uses where counted.insert(use.id).inserted {
                let bare = use.key.hasPrefix("skill:") && !use.key.contains("/")
                // Built-in slash commands such as /clear are not skills.
                guard let o = owners[use.key] ?? (bare && owners[use.key] == nil && disk.skills[String(use.key.dropFirst(6))] == nil && !use.key.dropFirst(6).contains(":")
                    ? nil : owner(use.key, nil)) else { continue }
                units[o]!.uses += 1
                usedBy[o, default: []].insert(i)
                if let t = use.time { units[o]!.lastUsed = max(units[o]!.lastUsed ?? .distantPast, t) }
                if let i = units[o]!.parts.firstIndex(where: { $0.id == use.key }) { units[o]!.parts[i].uses += 1 }
            }
        }
        // A session that called it had it loaded, even when the listing was deferred or compacted away.
        for (o, used) in usedBy {
            units[o]!.loaded += used.filter { isMain[$0] && !(loadedIn[o]?.contains($0) ?? false) }.count
            units[o]!.usedIn = used.count
        }
        mergeProjectPrompts(agent, &units, main: main)
        // Claude Code keeps its own last-used dates, reaching further back than the logs.
        if agent == .claude {
            for (name, v) in json(home + "/.claude.json")["skillUsage"] as? [String: Any] ?? [:] {
                guard let ms = (v as? [String: Any])?["lastUsedAt"] as? Double else { continue }
                let key = "skill:" + name
                guard let o = owners[key], units[o]!.kind != .host else { continue }
                units[o]!.lastUsed = max(units[o]!.lastUsed ?? .distantPast, Date(timeIntervalSince1970: ms / 1000))
            }
        }
        return units.values.filter { $0.kind != .host || $0.loaded > 0 }.map { u in
            let plugin = disk.plugins.first { u.kind == .plugin && $0.id == u.name }
            return judge(u, born: born[u.id], hooks: plugin.map { $0.hooks.contains("command") } ?? false, statusLine: plugin?.statusLine ?? false, now: now)
        }
    }

    /// Files that belong to one project (or one of its worktrees) would drown the list; show them as one row.
    private func mergeProjectPrompts(_ agent: AgentKind, _ units: inout [String: ContextUnit], main: [SessionFacts]) {
        let rare = units.values.filter { $0.kind == .prompt && $0.loaded * 10 < main.count }
        guard rare.count > 1 else { return }
        let keys = Set(rare.compactMap(\.path).map { "prompt:" + $0 })
        let sums = main.map { s in s.parts.filter { keys.contains($0.key) }.reduce(0) { $0 + $1.value.tokens } }.filter { $0 > 0 }
        var u = ContextUnit(id: "\(agent.rawValue)/prompt/projects", agent: agent, kind: .prompt, name: "各项目的说明文件（\(rare.count) 个）")
        u.loaded = sums.count
        u.tokens = sums.reduce(0, +) / max(sums.count, 1)
        u.parts = rare.sorted { ($0.tokens ?? 0) > ($1.tokens ?? 0) }
            .map { .init(id: $0.id, kind: "prompt", name: $0.name, about: "载入 \($0.loaded) 次", tokens: $0.tokens ?? 0, uses: 0) }
        rare.forEach { units[$0.id] = nil }
        units[u.id] = u
    }

    private func short(_ p: String) -> String { p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p }

    /// Plain rules, good enough without an AI. Errs towards keeping.
    private func judge(_ u: ContextUnit, born: Date?, hooks: Bool, statusLine: Bool, now: Date) -> ContextUnit {
        var u = u
        func say(_ v: ContextUnit.Verdict, _ r: String) { u.verdict = v; u.reason = r }
        let tokens = u.tokens ?? 0
        let idle = u.lastUsed.map { Int(now.timeIntervalSince($0) / 86400) }
        let unused = "近期载入 \(u.loaded) 次，没用过" + (idle.map { "；上次用是 \($0) 天前" } ?? "；也没有更早的使用记录")
        if u.kind == .host { say(.none, "由 Agent、App 或项目带入，不在你的全局安装里") }
        else if u.disabled { say(.none, "已停用，不占上下文") }
        else if u.kind == .prompt {
            if u.path == nil { say(.none, "只在对应项目里载入") }
            else if tokens > 3000 { say(.watch, "每次都会读进来，偏长，可以精简") }
            else { say(.none, "每次都会读进来") }
        }
        else if statusLine { say(.keep, "状态栏在用") }
        else if u.uses > 0, tokens > 500, u.uses * 50 < u.loaded { say(.watch, "载入 \(u.loaded) 次只用了 \(u.uses) 次，占得多用得少") }
        else if u.uses > 0 { say(.keep, "在用") }
        else if let born, now.timeIntervalSince(born) < 14 * 86400 { say(.watch, "刚装不久，还看不出来") }
        else if u.tokens == nil { say(.watch, "没有调用记录，日志里也没记它占多少") }
        else if let idle, idle < 60 { say(.watch, unused) }
        else if u.parts.isEmpty && u.kind == .plugin { say(.watch, "只有 hook 或界面功能，统计不到调用") }
        else if u.loaded < 20 { say(.watch, "只载入过 \(u.loaded) 次，数据还不够") }
        // Hooks may be doing useful work unseen, unless they mostly fail.
        else if hooks, u.hookErrors < 20, (idle ?? 0) < 90 { say(.watch, unused + "。但它带 hook，可能在后台起作用") }
        else { say(.remove, unused) }
        if u.hookErrors > 0 { u.reason += "；它的 hook 报错或超时 \(u.hookErrors) 次" }
        return u
    }
}
