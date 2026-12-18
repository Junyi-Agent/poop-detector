import Foundation

/// Where one removable thing lives: an item inside a config file, or an entry in a watched folder.
public struct ItemRef: Codable, Hashable, Sendable {
    public var path: String
    public var item: String?     // ConfigItem id inside the file at `path`
    public var entry: String?    // name inside the folder at `path`
    public init(path: String, item: String? = nil, entry: String? = nil) { self.path = path; self.item = item; self.entry = entry }

    /// What can be deleted without breaking the tool that owns the file. Prompts and shell files are the user's own prose.
    public var removable: Bool { supports(.delete) }

    public func supports(_ mode: EditMode) -> Bool {
        if entry != nil { return mode == .delete }
        guard let id = item else { return false }
        switch mode {
        case .delete:
            return ["mcp:", "hook:", "plugin:", "market:", "env:", "installed:"].contains { id.hasPrefix($0) } || id == "statusLine" || id == "apiKeyHelper"
        case .disable, .enable:
            // Only where the agent itself has an on/off switch: plugins, and Codex MCP servers (enabled = false).
            if id.hasPrefix("plugin:") { return !(path as NSString).lastPathComponent.hasPrefix("opencode") }
            return id.hasPrefix("mcp:") && path.hasSuffix(".toml")
        }
    }
}

/// What to do with an item: take it out, or flip the switch the agent already has for it.
public enum EditMode: String, Codable, Sendable {
    case delete, disable, enable
    public var title: String { switch self { case .delete: "删除"; case .disable: "停用"; case .enable: "启用" } }
}

/// New contents of a config file with some items taken out. Only the bytes of those items change.
public enum Removal {
    public static func json(_ data: Data, path: String, ids: [String], mode: EditMode = .delete) throws -> Data {
        var doc = JSONSurgery(data)
        for id in ids {
            guard let item = ConfigParser.jsonItems(doc.data, path: path)?.first(where: { $0.id == id }) else {
                throw PoopError("找不到这一项，可能已经被移除了")
            }
            let kp = item.keyPath
            var ok: Bool
            switch true {
            case id.hasPrefix("plugin:") && kp == ["enabledPlugins"]:
                let at = kp + [String(id.dropFirst(7))]
                switch mode {
                case .delete: ok = doc.set(nil, at: at)
                case .disable: ok = doc.set(Data("false".utf8), at: at)
                case .enable: ok = doc.set(Data("true".utf8), at: at)
                }
            case mode != .delete:
                throw PoopError("这一项没有开关，只能删除")
            case id.hasPrefix("mcp:"):
                let scope = kp.first == "projects" && kp.count > 1 ? kp[1] : ""
                ok = doc.set(nil, at: kp + [String(id.dropFirst(("mcp:" + scope + ":").count))])
            case id.hasPrefix("installed:"):
                ok = doc.set(nil, at: ["plugins", String(id.dropFirst(10))])
            case id.hasPrefix("market:"):
                ok = doc.set(nil, at: kp == ["extraKnownMarketplaces"] ? kp + [String(id.dropFirst(7))] : kp)
            case id.hasPrefix("env:"):
                ok = doc.set(nil, at: ["env", String(id.dropFirst(4))])
            case id == "statusLine" || id == "apiKeyHelper":
                ok = doc.set(nil, at: [id])
            case id.hasPrefix("hook:"):
                ok = try removeHook(&doc, id)
            default:
                throw PoopError("这一项不能在这里移除")
            }
            guard ok else { throw PoopError("没能找到它在文件里的位置") }
        }
        // Never write back something that no longer parses, or that still has the item.
        guard let left = ConfigParser.jsonItems(doc.data, path: path) else { throw PoopError("改完不是合法 JSON，已放弃") }
        try check(left, ids, mode)
        return doc.data
    }

    /// hooks.<event> is a list of matcher groups, each with its own list. Only that event's list is rewritten.
    private static func removeHook(_ doc: inout JSONSurgery, _ id: String) throws -> Bool {
        let rest = id.dropFirst(5)
        guard let colon = rest.firstIndex(of: ":"), rest.count > 65 else { return false }
        let event = String(rest[..<colon]), hash = String(rest.suffix(64))
        let matcher = String(rest[rest.index(after: colon)..<rest.index(rest.endIndex, offsetBy: -65)])
        guard let raw = doc.value(at: ["hooks", event]),
              let groups = try? JSONSerialization.jsonObject(with: raw, options: [.json5Allowed]) as? [Any] else { return false }
        var out: [Any] = [], hit = false
        for g in groups {
            guard var group = g as? [String: Any], (group["matcher"] as? String ?? "") == matcher else { out.append(g); continue }
            func same(_ h: [String: Any]) -> Bool {
                let what = (h["command"] as? String) ?? (h["url"] as? String) ?? ConfigParser.canonical(h)
                return sha(Data(what.utf8)) == hash
            }
            if let list = group["hooks"] as? [[String: Any]] {
                let kept = list.filter { !same($0) }
                hit = hit || kept.count < list.count
                if kept.isEmpty { continue }
                group["hooks"] = kept
                out.append(group)
            } else if same(group) { hit = true } else { out.append(g) }
        }
        guard hit else { return false }
        if out.isEmpty {
            guard doc.set(nil, at: ["hooks", event]) else { return false }
            // An empty "hooks" object is harmless, but tidy it when it is all that was left.
            if let h = doc.value(at: ["hooks"]), (try? JSONSerialization.jsonObject(with: h) as? [String: Any])?.isEmpty == true {
                _ = doc.set(nil, at: ["hooks"])
            }
            return true
        }
        let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return doc.set(data, at: ["hooks", event])
    }

    public static func toml(_ text: String, ids: [String], mode: EditMode = .delete) throws -> String {
        var lines = text.components(separatedBy: "\n")
        for id in ids {
            let blocks = ConfigParser.tomlBlocks(lines).filter { $0.id == id }
            guard !blocks.isEmpty else { throw PoopError("找不到这一项，可能已经被移除了") }
            if mode != .delete {
                // Codex keeps a switch in the block itself: [plugins."x"] or [mcp_servers.x] with enabled = true|false.
                guard id.hasPrefix("plugin:") || id.hasPrefix("mcp:") else { throw PoopError("这一项没有开关，只能删除") }
                let b = blocks[0], line = "enabled = \(mode == .enable)"
                if let i = b.lines.first(where: { lines[$0].range(of: #"^\s*enabled\s*="#, options: .regularExpression) != nil }) {
                    lines[i] = line
                } else {
                    lines.insert(line, at: b.lines.lowerBound + 1)
                }
                continue
            }
            guard ["mcp:", "market:", "hook:", "plugin:"].contains(where: id.hasPrefix) else { throw PoopError("这一项不能在这里删除") }
            // A block runs up to the next header, so the blank line after it goes too.
            for b in blocks.reversed() { lines.removeSubrange(b.lines) }
        }
        let out = lines.joined(separator: "\n")
        try check(ConfigParser.tomlItems(out), ids, mode)
        return out
    }

    /// Never write back something that did not end up the way it was asked.
    private static func check(_ left: [ConfigItem], _ ids: [String], _ mode: EditMode) throws {
        for id in ids {
            let now = left.first { $0.id == id }
            switch mode {
            case .delete: if now != nil { throw PoopError("没能删除干净，已放弃") }
            case .disable: if now?.off != true { throw PoopError("没能停用，已放弃") }
            case .enable: if now == nil || now?.off == true { throw PoopError("没能启用，已放弃") }
            }
        }
    }
}
