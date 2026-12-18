import Foundation

/// One meaningful thing inside a config file: a hook, an MCP server, a plugin...
public struct ConfigItem: Codable, Hashable, Sendable {
    public var category: Category
    public var id: String        // stable identity within the file
    public var summary: String   // safe to show
    public var digest: String    // full value, hashed
    public var keyPath: [String] // JSON key path, or [toml item name]
    public var evidence: String  // text used to guess the source, redacted
    public var off: Bool? = nil  // switched off in place (a plugin set to false, a Codex block with enabled = false)
}

public enum ConfigParser {
    /// nil means the file could not be parsed (often: caught half-written).
    public static func items(_ data: Data, kind: Target.Kind, path: String) -> [ConfigItem]? {
        switch kind {
        case .json: jsonItems(data, path: path)
        case .toml: String(data: data, encoding: .utf8).map(tomlItems)
        case .text, .dir: []
        }
    }

    // MARK: JSON

    static func jsonItems(_ data: Data, path: String) -> [ConfigItem]? {
        if data.allSatisfy({ $0 == 32 || $0 == 10 || $0 == 13 || $0 == 9 }) { return [] }
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed, .fragmentsAllowed]) else { return nil }
        guard let root = any as? [String: Any] else { return [] }
        let file = (path as NSString).lastPathComponent
        var out: [ConfigItem] = []

        if let hooks = root["hooks"] as? [String: Any] {
            for (event, groups) in hooks { out += hookItems(event, groups) }
        }
        var mcpKeys = ["mcpServers", "mcp", "context_servers"]
        if file == "mcp.json" { mcpKeys.append("servers") }
        for key in mcpKeys {
            guard var servers = root[key] as? [String: Any] else { continue }
            var kp = [key]
            if let inner = servers["servers"] as? [String: Any] { servers = inner; kp.append("servers") }
            out += servers.filter { $0.value is [String: Any] }.map { mcpItem($0.key, $0.value, keyPath: kp, scope: nil) }
        }
        for (project, v) in root["projects"] as? [String: Any] ?? [:] {
            for (name, def) in (v as? [String: Any])?["mcpServers"] as? [String: Any] ?? [:] {
                out.append(mcpItem(name, def, keyPath: ["projects", project, "mcpServers"], scope: project))
            }
        }
        for (name, on) in root["enabledPlugins"] as? [String: Any] ?? [:] {
            var i = item(.plugin, "plugin:" + name, "插件 \(name)", on, ["enabledPlugins"])
            i.off = (on as? Bool) == false
            out.append(i)
        }
        for (name, v) in root["extraKnownMarketplaces"] as? [String: Any] ?? [:] {
            out.append(item(.plugin, "market:" + name, "插件市场 \(name)", v, ["extraKnownMarketplaces"]))
        }
        if file == "installed_plugins.json" {
            // Versions change on every auto-update; only which plugins exist matters.
            for name in (root["plugins"] as? [String: Any] ?? [:]).keys {
                out.append(item(.plugin, "installed:" + name, "已安装插件 \(name)", name, ["plugins"]))
            }
        }
        if file == "known_marketplaces.json" {
            for name in root.keys { out.append(item(.plugin, "market:" + name, "插件市场 \(name)", name, [name])) }
        }
        if file.hasPrefix("opencode.json") {
            for p in root["plugin"] as? [Any] ?? [] {
                let name = (p as? String) ?? canonical(p)
                out.append(item(.plugin, "plugin:" + name, "插件 \(Redact.text(name))", p, ["plugin"]))
            }
        }
        if let env = root["env"] as? [String: Any] {
            for (name, v) in env { out.append(item(.env, "env:" + name, "环境变量 \(name)", v, ["env"])) }
        }
        for key in ["statusLine", "apiKeyHelper"] {
            guard let v = root[key] else { continue }
            let cmd = (v as? String) ?? ((v as? [String: Any])?["command"] as? String) ?? ""
            out.append(item(.hook, key, "\(key) → \(Redact.text(cmd))", v, [key], evidence: cmd))
        }
        return out
    }

    private static func hookItems(_ event: String, _ groups: Any) -> [ConfigItem] {
        guard let groups = groups as? [Any] else { return [] }
        var out: [ConfigItem] = []
        for g in groups.compactMap({ $0 as? [String: Any] }) {
            let matcher = g["matcher"] as? String ?? ""
            for h in (g["hooks"] as? [[String: Any]]) ?? [g] {
                let what = (h["command"] as? String) ?? (h["url"] as? String) ?? canonical(h)
                let label = matcher.isEmpty ? event : "\(event)(\(matcher))"
                out.append(item(.hook, "hook:\(event):\(matcher):\(sha(Data(what.utf8)))",
                                "\(label) → \(Redact.text(what))", h, ["hooks"], evidence: what))
            }
        }
        return out
    }

    private static func mcpItem(_ name: String, _ def: Any, keyPath: [String], scope: String?) -> ConfigItem {
        let d = def as? [String: Any] ?? [:]
        let args = (d["args"] as? [Any] ?? []).map { "\($0)" }.joined(separator: " ")
        let cmd = (d["command"] as? String) ?? (d["command"] as? [Any])?.map { "\($0)" }.joined(separator: " ")
        let what = cmd.map { $0 + (args.isEmpty ? "" : " " + args) }
            ?? (d["url"] as? String ?? d["httpUrl"] as? String).flatMap { URL(string: $0)?.host } ?? ""
        let place = scope.map { "（项目 \(($0 as NSString).lastPathComponent)）" } ?? ""
        return item(.mcp, "mcp:\(scope ?? ""):\(name)", "MCP \(name)\(place) → \(Redact.text(what))", def, keyPath,
                    evidence: name + " " + what)
    }

    private static func item(_ c: Category, _ id: String, _ summary: String, _ value: Any, _ kp: [String],
                             evidence: String = "") -> ConfigItem {
        ConfigItem(category: c, id: id, summary: String(summary.prefix(300)), digest: sha(Data(canonical(value).utf8)),
                   keyPath: kp, evidence: Redact.text(evidence))
    }

    static func canonical(_ v: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed]) else { return "\(v)" }
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: TOML (Codex config.toml) — tables are enough, no full parser needed

    struct TomlBlock { var id: String; var category: Category; var label: String; var lines: Range<Int> }

    static func tomlBlocks(_ lines: [String]) -> [TomlBlock] {
        var out: [TomlBlock] = []
        var start = 0
        var current: (String, Category, String)?
        func close(_ end: Int) {
            if let (id, c, label) = current { out.append(TomlBlock(id: id, category: c, label: label, lines: start..<end)) }
        }
        var topLevel = true
        var multiline = false
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let wasMultiline = multiline
            if (line.components(separatedBy: "\"\"\"").count + line.components(separatedBy: "'''").count) % 2 == 1 { multiline.toggle() }
            if wasMultiline { continue }
            if line.range(of: #"^\[\[?[^\[\]"']([^\[\]]|"[^"]*")*\]\]?\s*(#.*)?$"#, options: .regularExpression) != nil {
                close(i)
                topLevel = false
                start = i
                current = tomlTable(splitTomlKey(line))
            } else if topLevel, line.range(of: #"^notify\s*="#, options: .regularExpression) != nil {
                out.append(TomlBlock(id: "notify", category: .hook, label: "notify", lines: i..<(i + 1)))
            }
        }
        close(lines.count)
        return out
    }

    private static func splitTomlKey(_ header: String) -> [String] {
        var parts: [String] = [], cur = "", quote: Character?
        for ch in header.drop(while: { $0 == "[" }) {
            if let q = quote { if ch == q { quote = nil } else { cur.append(ch) } }
            else if ch == "\"" || ch == "'" { quote = ch }
            else if ch == "." { parts.append(cur); cur = "" }
            else if ch == "]" { break }
            else if ch != " " { cur.append(ch) }
        }
        return parts + [cur]
    }

    private static func tomlTable(_ key: [String]) -> (String, Category, String)? {
        switch key[0] {
        case "mcp_servers" where key.count > 1: ("mcp:" + key[1], .mcp, "MCP " + key[1])
        case "plugins" where key.count > 1: ("plugin:" + key[1], .plugin, "插件 " + key[1])
        case "marketplaces" where key.count > 1: ("market:" + key[1], .plugin, "插件市场 " + key[1])
        case "hooks" where key.count == 1 || key[1] != "state":
            ("hook:" + key.dropFirst().joined(separator: "."), .hook, key.count == 1 ? "Hooks" : "Hook " + key.dropFirst().joined(separator: "."))
        default: nil
        }
    }

    static func tomlItems(_ text: String) -> [ConfigItem] {
        let lines = text.components(separatedBy: "\n")
        var bodies: [String: (TomlBlock, String)] = [:]
        for b in tomlBlocks(lines) {
            let body = lines[b.lines].map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("last_updated") }.joined(separator: "\n")
            bodies[b.id] = (bodies[b.id]?.0 ?? b, (bodies[b.id]?.1 ?? "") + body + "\n")
        }
        return bodies.values.map { b, body in
            let cmd = body.components(separatedBy: "\n").first { $0.hasPrefix("command") || $0.hasPrefix("url") || $0.hasPrefix("notify") } ?? ""
            let off = body.components(separatedBy: "\n").contains { $0.range(of: #"^enabled\s*=\s*false"#, options: .regularExpression) != nil }
            return ConfigItem(category: b.category, id: b.id, summary: cmd.isEmpty ? b.label : "\(b.label) → \(Redact.text(cmd))",
                              digest: sha(Data(body.utf8)), keyPath: [b.id], evidence: Redact.text(b.label + " " + cmd),
                              off: off ? true : (b.id.hasPrefix("plugin:") || b.id.hasPrefix("mcp:") ? false : nil))
        }
    }

    /// Puts the named items of `current` back to how they are in `before`, touching nothing else.
    static func restoreToml(current: String, before: String, ids: Set<String>) -> String {
        var lines = current.components(separatedBy: "\n")
        let oldLines = before.components(separatedBy: "\n")
        let oldBlocks = tomlBlocks(oldLines)
        for id in ids.sorted() {
            let mine = tomlBlocks(lines).filter { $0.id == id }
            let old = oldBlocks.filter { $0.id == id }.flatMap { Array(oldLines[$0.lines]) }
            var at = mine.first?.lines.lowerBound
            for b in mine.reversed() { lines.removeSubrange(b.lines) }
            guard !old.isEmpty else { continue }
            if at == nil { at = id == "notify" ? 0 : lines.count }
            if at == lines.count, let last = lines.last, !last.isEmpty { lines.append(""); at = lines.count }
            lines.insert(contentsOf: old, at: at!)
        }
        return lines.joined(separator: "\n")
    }
}

public enum Redact {
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"(?i)([\w-]*(?:key|token|secret|passw(?:or)?d|credential|auth)[\w-]*["']?\s*[=:]\s*["']?)[^\s"']{4,}"#, "$1•••"),
        (#"(?i)(--?[\w-]*(?:key|token|secret|password)[\w-]*\s+)[^\s"'-][^\s"']{3,}"#, "$1•••"),
        (#"(?i)(bearer\s+)\S+"#, "$1•••"),
        (#"\b(sk-|ghp_|gho_|xox[bp]-|AKIA)[\w-]{8,}"#, "$1•••"),
        (#"(://[^/\s:@]+:)[^@\s/]+@"#, "$1•••@"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    public static func text(_ s: String) -> String {
        patterns.reduce(s) { acc, p in
            p.0.stringByReplacingMatches(in: acc, range: NSRange(acc.startIndex..., in: acc), withTemplate: p.1)
        }
    }
}
