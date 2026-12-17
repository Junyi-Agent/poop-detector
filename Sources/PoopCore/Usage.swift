import Foundation

public enum AgentKind: String, Codable, CaseIterable, Sendable {
    case claude, codex
    public var title: String { self == .claude ? "Claude Code" : "Codex" }
}

/// What one session file shows: what was put in front of the model, and what got used.
struct SessionFacts: Codable {
    struct Part: Codable { var kind: String; var name: String; var tokens: Int; var path: String?; var about: String? }
    struct Use: Codable { var id: String; var key: String; var time: Date? }
    var agent: AgentKind
    var isSub: Bool
    var time: Date
    var parts: [String: Part] = [:]   // "skill:x", "agent:x", "mcp:x", "prompt:/path", "hook:cmd"
    var uses: [Use] = []
    var hookErrors: [String: Int] = [:]
}

public enum Tokens {
    /// Rough count: about 4 ASCII characters, or one CJK character, per token.
    public static func estimate(_ s: String) -> Int {
        var ascii = 0, wide = 0
        for u in s.unicodeScalars { if u.isASCII { ascii += 1 } else { wide += 1 } }
        return (ascii + 3) / 4 + wide
    }
}

/// Reads session logs. Only lines carrying listings or calls are decoded; conversation text is never kept.
enum SessionReader {
    private static let claudeNeedles = [
        #""type":"skill_listing""#, #""type":"agent_listing_delta""#, #""type":"mcp_instructions_delta""#,
        #""type":"deferred_tools_delta""#, #""type":"instructions""#, #""type":"hook_"#,
        #""name":"Skill""#, #""name":"Agent""#, #""name":"Task""#, #""name":"mcp__"#, "<command-name>",
    ]
    private static let codexNeedles = [#""McpToolCall""#, "SKILL.md"]

    static func read(_ path: String, agent: AgentKind, modified: Date) -> SessionFacts? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        var facts = SessionFacts(agent: agent, isSub: path.contains("/subagents/"), time: modified)
        for line in lines(in: data, containing: agent == .claude ? claudeNeedles : codexNeedles) {
            guard let d = try? JSONSerialization.jsonObject(with: data.subdata(in: line)) as? [String: Any] else { continue }
            agent == .claude ? claude(d, &facts) : codex(d, &facts)
        }
        return facts
    }

    /// Ranges of the lines holding any needle, in file order.
    private static func lines(in data: Data, containing needles: [String]) -> [Range<Int>] {
        var starts: [Int: Int] = [:]
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            for n in needles {
                let needle = Array(n.utf8)
                var at = 0
                while at < raw.count, let hit = memmem(base + at, raw.count - at, needle, needle.count) {
                    let pos = base.distance(to: UnsafeRawPointer(hit))
                    var s = pos
                    while s > 0, raw[s - 1] != 10 { s -= 1 }
                    let e = memchr(base + pos, 10, raw.count - pos).map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                    starts[s] = e
                    at = e + 1
                }
            }
        }
        return starts.sorted { $0.key < $1.key }.map { $0.key..<$0.value }
    }

    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static func time(_ d: [String: Any]) -> Date? { (d["timestamp"] as? String).flatMap { iso.date(from: $0) } }

    // MARK: Claude Code

    private static func claude(_ d: [String: Any], _ f: inout SessionFacts) {
        if let a = d["attachment"] as? [String: Any], let type = a["type"] as? String {
            if !f.isSub { attachment(type, a, rendered: d["rendered"], &f) }
            return
        }
        guard let m = d["message"] as? [String: Any] else { return }
        if d["type"] as? String == "assistant" {
            for c in m["content"] as? [[String: Any]] ?? [] where c["type"] as? String == "tool_use" {
                guard let name = c["name"] as? String, let id = c["id"] as? String else { continue }
                let input = c["input"] as? [String: Any] ?? [:]
                var key: String?
                if name == "Skill" { key = (input["skill"] as? String).map { "skill:" + $0 } }
                else if name == "Agent" || name == "Task" { key = (input["subagent_type"] as? String).map { "agent:" + $0 } }
                else if let server = server(name) { key = "mcp:" + server }
                if let key { f.uses.append(.init(id: id, key: key, time: time(d))) }
            }
        } else if d["type"] as? String == "user", let text = m["content"] as? String, text.hasPrefix("<command-"),
                  let r = text.range(of: #"<command-name>/?[^<]+"#, options: .regularExpression) {
            let name = text[r].dropFirst("<command-name>".count).drop { $0 == "/" }
            f.uses.append(.init(id: d["uuid"] as? String ?? UUID().uuidString, key: "skill:" + name, time: time(d)))
        }
    }

    static func server(_ tool: String) -> String? {
        guard tool.hasPrefix("mcp__") else { return nil }
        return tool.dropFirst(5).components(separatedBy: "__").first
    }

    private static func attachment(_ type: String, _ a: [String: Any], rendered: Any?, _ f: inout SessionFacts) {
        func strings(_ k: String) -> [String] { a[k] as? [String] ?? [] }
        func put(_ kind: String, _ name: String, _ tokens: Int, add: Bool = false, path: String? = nil, about: String? = nil) {
            let key = kind + ":" + (path ?? name)
            let before = add ? f.parts[key]?.tokens ?? 0 : 0
            f.parts[key] = .init(kind: kind, name: name, tokens: before + tokens, path: path, about: about ?? f.parts[key]?.about)
        }
        switch type {
        case "skill_listing":
            // "- name: description", where a description may itself span lines.
            let names = strings("names").sorted { $0.count > $1.count }
            var current: String?, chunk = ""
            func flush() {
                guard let n = current else { return }
                put("skill", n, Tokens.estimate(chunk), about: String(chunk.dropFirst(n.count + 4).prefix(240)))
            }
            for line in (a["content"] as? String ?? "").components(separatedBy: "\n") {
                if line.hasPrefix("- "), let n = names.first(where: { line.hasPrefix("- \($0):") || line == "- \($0)" }) {
                    flush(); current = n; chunk = line
                } else { chunk += "\n" + line }
            }
            flush()
        case "agent_listing_delta":
            let builtIn = Set(strings("builtInTypes"))
            for (n, l) in zip(strings("addedTypes"), strings("addedLines")) where !builtIn.contains(n) {
                put("agent", n, Tokens.estimate(l), about: String(l.dropFirst(n.count + 4).prefix(240)))
            }
        case "mcp_instructions_delta":
            for (n, b) in zip(strings("addedNames"), strings("addedBlocks")) { put("mcp", normalise(n), Tokens.estimate(b), add: true) }
        case "deferred_tools_delta":
            for l in strings("addedLines") { if let s = server(l) { put("mcp", s, Tokens.estimate(l), add: true) } }
        case "instructions":
            for file in a["files"] as? [[String: Any]] ?? [] {
                guard let p = file["path"] as? String, let c = file["content"] as? String else { continue }
                put("prompt", (p as NSString).lastPathComponent, Tokens.estimate(c), path: p)
            }
        case "hook_non_blocking_error", "hook_cancelled":
            f.hookErrors[a["command"] as? String ?? "", default: 0] += 1
        case "hook_success":
            // Without `rendered` the output was logged but never shown to the model.
            let seen = rendered == nil ? "" : a["content"] as? String ?? ""
            if let c = a["command"] as? String { put("hook", c, Tokens.estimate(seen), add: true) }
        default: break
        }
    }

    /// Tool names carry server names with anything unusual replaced by "_".
    static func normalise(_ server: String) -> String {
        server.replacingOccurrences(of: #"[^A-Za-z0-9_-]"#, with: "_", options: .regularExpression)
    }

    // MARK: Codex

    private static func codex(_ d: [String: Any], _ f: inout SessionFacts) {
        guard let p = d["payload"] as? [String: Any] else { return }
        if let item = p["item"] as? [String: Any], item["type"] as? String == "McpToolCall" {
            if let s = item["server"] as? String, let id = item["id"] as? String {
                f.uses.append(.init(id: id, key: "mcp:" + normalise(s), time: time(d)))
            }
            return
        }
        let type = p["type"] as? String
        if type == "custom_tool_call" || type == "function_call" {
            // Codex has no skill tool: using a skill means opening its SKILL.md.
            let text = (p["input"] as? String ?? "") + (p["arguments"] as? String ?? "")
            for path in Set(matches(#"[\w.~/@-]+/SKILL\.md"#, text)) {
                let name = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                f.uses.append(.init(id: "\(p["call_id"] as? String ?? UUID().uuidString)/\(name)", key: "skill:" + name, time: time(d)))
            }
            return
        }
        var listing = ((p["state"] as? [String: Any])?["host_skills"] as? [String: Any])?["body"] as? String
        if listing == nil, p["role"] as? String == "developer" {
            listing = (p["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.first { $0.contains("### Available skills\n") }
        }
        guard let listing, let r = listing.range(of: "### Available skills\n") else { return }
        let roots = Dictionary(listing[..<r.lowerBound].components(separatedBy: "\n").compactMap { l -> (String, String)? in
            let q = l.components(separatedBy: "`")
            return q.count >= 4 && l.hasPrefix("- `") ? (q[1], q[3]) : nil
        }, uniquingKeysWith: { a, _ in a })
        for line in listing[r.upperBound...].components(separatedBy: "\n") {
            if line.hasPrefix("#") || line.hasPrefix("</") { break }
            guard line.hasPrefix("- "), let file = matches(#"\((?:file|path): [^)]+\)"#, line).last else { continue }
            var path = String(file.dropLast().drop { $0 != " " }.dropFirst())
            if let root = roots[path.components(separatedBy: "/")[0]] { path = root + path.drop { $0 != "/" } }
            let name = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            f.parts["skill:" + name] = .init(kind: "skill", name: name, tokens: Tokens.estimate(line), path: path,
                                             about: line.range(of: ": ").map { String(line[$0.upperBound...].prefix(240)) })
        }
    }

    private static func matches(_ pattern: String, _ s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: pattern)
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range, in: s).map { String(s[$0]) } }
    }
}

/// Facts for every recent session. Results are cached per file, so later runs read only what changed.
final class SessionLibrary {
    struct Cached: Codable { var size: Int; var modified: Date; var facts: SessionFacts }
    struct Cache: Codable { var version: Int; var files: [String: Cached] }
    static let version = 1
    let home: String, cachePath: String?
    init(home: String, cachePath: String?) { self.home = home; self.cachePath = cachePath }

    /// ~/.claude, ~/.claude-*, ~/.kettu/agents/claude-code~*, and the same for Codex.
    func agentHomes(_ agent: AgentKind) -> [String] {
        let fm = FileManager.default, short = "." + agent.rawValue, boxed = agent == .claude ? "claude-code" : "codex"
        let top = ((try? fm.contentsOfDirectory(atPath: home)) ?? []).filter { $0 == short || $0.hasPrefix(short + "-") }.map { home + "/" + $0 }
        let box = home + "/.kettu/agents"
        let inner = ((try? fm.contentsOfDirectory(atPath: box)) ?? []).filter { $0.hasPrefix(boxed) }.map { box + "/" + $0 }
        return (top + inner).sorted()
    }

    func load(since: Date, progress: (@Sendable (Int, Int) -> Void)? = nil) -> [SessionFacts] {
        let fm = FileManager.default
        var jobs: [(path: String, agent: AgentKind, size: Int, modified: Date)] = []
        var seen = Set<String>()
        for agent in AgentKind.allCases {
            for h in agentHomes(agent) {
                for sub in agent == .claude ? ["projects"] : ["sessions", "archived_sessions"] {
                    let root = realPath(h + "/" + sub)
                    guard seen.insert(root).inserted, let walk = fm.enumerator(
                        at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                    for case let u as URL in walk where u.pathExtension == "jsonl" {
                        guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                              let m = v.contentModificationDate, m >= since else { continue }
                        jobs.append((u.path, agent, v.fileSize ?? 0, m))
                    }
                }
            }
        }
        let old = cachePath.flatMap { fm.contents(atPath: $0) }.flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }
        let cache = old?.version == Self.version ? old!.files : [:]
        let work = jobs, lock = NSLock()
        nonisolated(unsafe) var out: [String: Cached] = [:]
        nonisolated(unsafe) var next = 0
        // Four readers: quick enough without taking over the machine.
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            while true {
                let i = lock.withLock { () -> Int in defer { next += 1 }; return next }
                guard i < work.count else { return }
                let j = work[i]
                var result = cache[j.path].flatMap { $0.size == j.size && abs($0.modified.timeIntervalSince(j.modified)) < 0.001 ? $0 : nil }
                if result == nil {
                    result = autoreleasepool { SessionReader.read(j.path, agent: j.agent, modified: j.modified) }
                        .map { Cached(size: j.size, modified: j.modified, facts: $0) }
                }
                if let result { lock.withLock { out[j.path] = result } }
                progress?(min(i + 1, work.count), work.count)
            }
        }
        if let cachePath, let d = try? JSONEncoder().encode(Cache(version: Self.version, files: out)) {
            fm.createFile(atPath: cachePath, contents: d, attributes: [.posixPermissions: 0o600])
        }
        return out.values.map(\.facts).sorted { $0.time > $1.time }
    }
}
