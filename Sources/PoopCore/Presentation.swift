import Foundation

/// Plain names for places people know, so paths can stay in the background.
public enum Place {
    private static let known: [(String, String)] = [
        (".claude", "Claude Code"), ("claude-code~", "Claude Code"), (".codex", "Codex"), ("codex~", "Codex"),
        (".gemini", "Gemini"), ("antigravity~", "Antigravity"), (".copilot", "Copilot"), (".cursor", "Cursor"), ("Cursor", "Cursor"),
        (".qwen", "Qwen Code"), (".kimi", "Kimi"), (".codebuddy", "CodeBuddy"), (".workbuddy", "WorkBuddy"), ("opencode", "opencode"),
        (".agents", "共享 Skill 目录"), ("LaunchAgents", "开机启动"), ("LaunchDaemons", "开机启动"), ("Code", "VS Code"),
        ("Claude", "Claude Desktop"), ("windsurf", "Windsurf"),
    ]

    public static func name(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        for p in parts {
            if let hit = known.first(where: { p == $0.0 || ($0.0.hasSuffix("~") && p.hasPrefix($0.0)) || ($0.0.hasPrefix(".") && (p.hasPrefix($0.0 + "-") || p.hasPrefix($0.0 + "."))) }) { return hit.1 }
        }
        guard let dot = parts.dropLast().first(where: { $0.hasPrefix(".") && $0 != ".config" }) else { return parts.last ?? path }
        return dot.dropFirst().capitalized
    }
}

/// Writes by one confirmed actor in one burst: one story, one decision.
public struct IncidentGroup: Identifiable, Sendable {
    public private(set) var incidents: [Incident]
    public var id: UUID { incidents[0].id }
    public var first: Incident { incidents[0] }
    public var ids: [UUID] { incidents.map(\.id) }
    public var who: String { first.who }
    public var status: Incident.Status { first.status }
    public var time: Date { first.time }
    public var confirmed: Bool { first.culprits.first?.confirmed == true }
    public var changeCount: Int { incidents.reduce(0) { $0 + $1.changes.count } }

    /// Guesses are never merged: two unknown writers must not look like one known one.
    public static func make(_ list: [Incident], window: TimeInterval = 120) -> [IncidentGroup] {
        var out: [IncidentGroup] = []
        for i in list.sorted(by: { $0.time > $1.time }) {
            let keys = Set(i.culprits.map(\.key))
            if !keys.isEmpty, i.culprits.allSatisfy(\.confirmed), let at = out.lastIndex(where: {
                $0.confirmed && $0.status == i.status && $0.first.offline == i.offline && Set($0.first.culprits.map(\.key)) == keys
                    && $0.incidents.last!.time.timeIntervalSince(i.time) < window
            }) { out[at].incidents.append(i) } else { out.append(IncidentGroup(incidents: [i])) }
        }
        return out
    }

    /// "给 Claude Code、Codex 加了 2 个 MCP、1 个 Hook；改了 .zshrc"
    public var headline: String {
        var sentences: [String] = []
        for verb in [Change.Verb.added, .modified, .removed] {
            var places: [String] = [], counts: [Category: Int] = [:], files: [String] = []
            for i in incidents {
                for c in i.changes where c.verb == verb {
                    if c.id == (i.path as NSString).lastPathComponent { if !files.contains(c.id) { files.append(c.id) }; continue }
                    counts[c.category, default: 0] += 1
                    let p = Place.name(i.path)
                    if c.category != .startup, !places.contains(p) { places.append(p) }
                }
            }
            let did = switch verb { case .added: "加了"; case .modified: "改了"; case .removed: "删了" }
            if !counts.isEmpty {
                let things = counts.sorted { ($1.value, $0.key.rawValue) < ($0.value, $1.key.rawValue) }
                    .map { $0.key.counted($0.value) }.joined(separator: "、")
                let shown = places.prefix(3).joined(separator: "、") + (places.count > 3 ? " 等 \(places.count) 处" : "")
                let prefix = places.isEmpty ? "" : (verb == .added ? "给 " : "动了 ") + shown + (verb == .added ? " " : "，")
                sentences.append(prefix + did + " " + things)
            }
            if !files.isEmpty { sentences.append((verb == .added ? "新建了 " : did + " ") + files.joined(separator: "、")) }
        }
        return sentences.joined(separator: "；")
    }
}
