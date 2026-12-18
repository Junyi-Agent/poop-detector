import Foundation

/// A way a memory file or skill is written that works against the agent, per Anthropic's own guides.
public struct Finding: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case problem      // breaks something now: a field the loader rejects, content that is dropped
        case suggestion   // worth considering; never counted as broken
    }
    public struct Edit: Codable, Hashable, Sendable {
        /// Must occur exactly once in the file. Empty means: append `new` at the end.
        public var old: String
        public var new: String
        public init(old: String, new: String) { self.old = old; self.new = new }
    }
    public var id: String { "\(rule)|\(path)|\(line ?? 0)|\(title.prefix(40))|\(edit.map { String($0.old.prefix(60)) } ?? "")" }
    public var rule: String
    public var kind: Kind
    public var path: String
    public var line: Int?
    public var title: String
    public var detail: String
    public var quote: [String] = []
    public var source: String
    public var edit: Edit?
    /// nil: the local rules. Otherwise the agent that said so.
    public var by: String?

    public init(rule: String, kind: Kind, path: String, line: Int? = nil, title: String, detail: String,
                quote: [String] = [], source: String, edit: Edit? = nil, by: String? = nil) {
        self.rule = rule; self.kind = kind; self.path = path; self.line = line; self.title = title
        self.detail = detail; self.quote = quote; self.source = source; self.edit = edit; self.by = by
    }
}

public enum Lint {
    public enum Doc {
        public static let skills = "https://platform.claude.com/docs/en/agents-and-tools/agent-skills/best-practices"
        public static let skillsCC = "https://code.claude.com/docs/en/skills"
        public static let memory = "https://code.claude.com/docs/en/memory"
        public static let practices = "https://code.claude.com/docs/en/best-practices"
        public static let prompting = "https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/claude-prompting-best-practices"
        public static let codex = "https://learn.chatgpt.com/docs/agent-configuration/agents-md"
    }

    public enum FileKind: String, Codable, Sendable { case claudeMemory, codexMemory, memoryIndex, skill }
    public struct File: Hashable, Sendable {
        public var path: String
        public var kind: FileKind
        /// The user's own file, as opposed to one shipped inside a plugin.
        public var own: Bool
    }

    /// Memory files and skills the user wrote. `projects` are memory files seen in past sessions.
    public static func files(home: String, projects: [String] = []) -> [File] {
        let fm = FileManager.default
        var out: [File] = [], seen = Set<String>()
        func add(_ p: String, _ k: FileKind) {
            var dir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &dir), !dir.boolValue, seen.insert(realPath(p)).inserted else { return }
            out.append(File(path: p, kind: k, own: true))
        }
        func kind(_ p: String) -> FileKind {
            let n = (p as NSString).lastPathComponent
            return n.hasPrefix("AGENTS") ? .codexMemory : n == "MEMORY.md" ? .memoryIndex : .claudeMemory
        }
        add(home + "/.claude/CLAUDE.md", .claudeMemory)
        for n in ["AGENTS.md", "AGENTS.override.md"] { add(home + "/.codex/" + n, .codexMemory) }
        for f in (try? fm.contentsOfDirectory(atPath: home + "/.claude/rules")) ?? [] where f.hasSuffix(".md") {
            add(home + "/.claude/rules/" + f, .claudeMemory)
        }
        for p in projects { add(p, kind(p)) }
        // A project's CLAUDE.md shadows an AGENTS.md beside it, so look at both.
        for p in projects where (p as NSString).lastPathComponent == "CLAUDE.md" {
            add((p as NSString).deletingLastPathComponent + "/AGENTS.md", .codexMemory)
        }
        for d in (try? fm.contentsOfDirectory(atPath: home + "/.claude/projects")) ?? [] {
            add("\(home)/.claude/projects/\(d)/memory/MEMORY.md", .memoryIndex)
        }
        for root in [".claude/skills", ".codex/skills", ".agents/skills"].map({ home + "/" + $0 }) {
            for d in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() where !d.hasPrefix(".") {
                add("\(root)/\(d)/SKILL.md", .skill)
            }
        }
        return out
    }

    public static func run(_ files: [File]) -> [Finding] {
        let byDir = Dictionary(grouping: files) { ($0.path as NSString).deletingLastPathComponent }
        return files.flatMap { f -> [Finding] in
            guard let d = FileManager.default.contents(atPath: f.path) else { return [] }
            let text = String(decoding: d, as: UTF8.self)
            var out = f.kind == .skill ? skill(f.path, text) : memory(f, text, siblings: byDir[(f.path as NSString).deletingLastPathComponent] ?? [])
            out += wording(f.path, text, skipFrontmatter: f.kind == .skill)
            return out
        }
    }

    // MARK: Memory files

    static func memory(_ f: File, _ text: String, siblings: [File]) -> [Finding] {
        var out: [Finding] = []
        let lines = text.components(separatedBy: "\n")
        let count = text.hasSuffix("\n") ? lines.count - 1 : lines.count
        let name = (f.path as NSString).lastPathComponent
        switch f.kind {
        case .memoryIndex:
            if count > 200 || text.utf8.count > 25_000 {
                out.append(.init(rule: "memory-index-over-limit", kind: .problem, path: f.path, line: 201,
                                 title: "记忆索引超长，后面的内容不会被读到",
                                 detail: "MEMORY.md 只载入前 200 行或 25KB，现在有 \(count) 行、\((text.utf8.count + 1023) / 1024)KB。每条记忆在索引里只留一行，细节放进单独的文件。",
                                 source: Doc.memory))
            }
        case .codexMemory:
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.init(rule: "codex-agents-empty", kind: .suggestion, path: f.path, title: "\(name) 是空的",
                                 detail: "Codex 会跳过空文件。写点内容，或者删掉它。", source: Doc.codex))
            } else if text.utf8.count > 32 * 1024 {
                out.append(.init(rule: "codex-agents-size", kind: .problem, path: f.path, title: "\(name) 超过 32KiB，超出的部分 Codex 不读",
                                 detail: "Codex 默认只拼接 32KiB 的 AGENTS.md（project_doc_max_bytes）。拆开，或者精简。", source: Doc.codex))
            }
        case .claudeMemory:
            if text.count > 40_000 {
                out.append(.init(rule: "claudemd-oversize", kind: .problem, path: f.path, title: "\(name) 超过 4 万字符",
                                 detail: "超过 40,000 字符时 Claude Code 会发出警告，每次会话都要带上这么多。把只在部分目录用到的规则移到 .claude/rules/ 并用 paths: 限定。",
                                 source: Doc.memory))
            } else if count >= 200 {
                out.append(.init(rule: "claudemd-too-long", kind: .suggestion, path: f.path, title: "\(name) 有 \(count) 行，偏长",
                                 detail: "官方建议每个 CLAUDE.md 少于 200 行：越长占的上下文越多，越不容易被遵守。只留下读代码看不出来的东西。",
                                 source: Doc.memory))
            }
            if count > 20, !lines.contains(where: { $0.range(of: #"^\s*(#|[-*+]\s|\d+\.\s)"#, options: .regularExpression) != nil }) {
                out.append(.init(rule: "claudemd-no-structure", kind: .suggestion, path: f.path, title: "\(name) 是大段文字，没有标题和列表",
                                 detail: "把相关的指令放在 Markdown 标题下，用列表写，比成段的文字更容易被遵守。", source: Doc.memory))
            }
            for (i, l) in lines.enumerated() {
                let bad = l.range(of: #"(^|\s)@(["'][^"']+["']|\S*\\[^ \s]\S*)"#, options: .regularExpression)
                if let bad, !l.trimmingCharacters(in: .whitespaces).hasPrefix("`") {
                    out.append(.init(rule: "claudemd-import-path-broken", kind: .problem, path: f.path, line: i + 1, title: "这个 @ 引用不会被载入",
                                     detail: "带引号或用反斜杠分隔目录的路径不会被导入。用 / 分隔，空格写成 \\ 加空格。",
                                     quote: [String(l[bad]).trimmingCharacters(in: .whitespaces)], source: Doc.memory))
                }
            }
            let imports = text.contains("@AGENTS.md") || text.contains("@./AGENTS.md")
            if name == "CLAUDE.md", !imports, let agents = siblings.first(where: { ($0.path as NSString).lastPathComponent == "AGENTS.md" }),
               FileManager.default.fileExists(atPath: agents.path) {
                out.append(.init(rule: "agentsmd-shadowed", kind: .suggestion, path: f.path, title: "旁边的 AGENTS.md 不会被 Claude 读到",
                                 detail: "同一目录有 CLAUDE.md 时，Claude Code 只读 CLAUDE.md。如果两边都该生效，在 CLAUDE.md 里加一行 @AGENTS.md 导入它。",
                                 source: Doc.memory, edit: .init(old: "", new: "@AGENTS.md\n")))
            } else if !imports, let i = lines.firstIndex(where: {
                $0.range(of: #"(?i)(read|see|follow|check|阅读|参考|查看|遵循|遵守).{0,24}AGENTS\.md"#, options: .regularExpression) != nil }) {
                out.append(.init(rule: "claudemd-read-agents-in-words", kind: .suggestion, path: f.path, line: i + 1, title: "用文字让 Claude 去读 AGENTS.md",
                                 detail: "只有 Claude 自己决定打开时才会看到 AGENTS.md。写成 @AGENTS.md，它就会随 CLAUDE.md 一起载入。",
                                 quote: [lines[i]], source: Doc.memory))
            }
        case .skill: break
        }
        return out
    }

    // MARK: Skills

    /// The YAML front matter, flattened: block scalars and folded lines become one string.
    static func frontmatter(_ text: String) -> (fields: [String: String], bodyStart: Int)? {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return nil }
        var fields: [String: String] = [:], key: String?
        for l in lines[1..<end] {
            if let m = l.firstMatch(of: #/^([A-Za-z0-9_-]+):\s*(.*)$/#) {
                key = String(m.1)
                var v = String(m.2).trimmingCharacters(in: .whitespaces)
                if ["|", ">", "|-", ">-", "|+", ">+"].contains(v) { v = "" }
                if v.count >= 2, let f = v.first, f == "\"" || f == "'", v.last == f { v = String(v.dropFirst().dropLast()) }
                fields[key!] = v
            } else if let k = key, l.first == " " || l.first == "\t" {
                let more = l.trimmingCharacters(in: .whitespaces)
                fields[k] = fields[k]!.isEmpty ? more : fields[k]! + " " + more
            }
        }
        return (fields, end + 1)
    }

    static func skill(_ path: String, _ text: String) -> [Finding] {
        var out: [Finding] = []
        let dir = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        guard let (f, start) = frontmatter(text) else {
            return [.init(rule: "skill-description-missing", kind: .problem, path: path, line: 1, title: "Skill「\(dir)」没有 front matter",
                          detail: "开头需要 --- 包起来的 name 和 description。Claude 靠 description 决定什么时候用它。", source: Doc.skills)]
        }
        let name = f["name"] ?? dir
        if let n = f["name"], n.range(of: #"^[a-z0-9-]{1,64}$"#, options: .regularExpression) == nil {
            out.append(.init(rule: "skill-name-invalid", kind: .problem, path: path, line: 2, title: "Skill 名称「\(n)」不合规",
                             detail: "name 只能用小写字母、数字和连字符，最多 64 个字符。", source: Doc.skills))
        } else if ["helper", "utils", "tools", "documents", "data", "files"].contains(name) {
            out.append(.init(rule: "skill-name-vague", kind: .suggestion, path: path, line: 2, title: "Skill 名称「\(name)」太笼统",
                             detail: "helper、utils、tools 这样的名字很难和别的 Skill 区分。用具体的动名词，比如 processing-pdfs。", source: Doc.skills))
        }
        let desc = f["description"] ?? ""
        if desc.isEmpty {
            out.append(.init(rule: "skill-description-missing", kind: .problem, path: path, line: 2, title: "Skill「\(name)」没有 description",
                             detail: "description 是必填的。Claude 靠它决定什么时候用这个 Skill：写清楚它做什么、什么时候用。", source: Doc.skills))
        } else {
            if desc.count > 1024 {
                out.append(.init(rule: "skill-description-too-long", kind: .problem, path: path, line: 2, title: "Skill「\(name)」的 description 超过 1024 字符",
                                 detail: "现在有 \(desc.count) 个字符，超出上限。把最关键的用途放前面，其余移到正文。", source: Doc.skills))
            } else if desc.count + (f["when_to_use"]?.count ?? 0) > 1536 {
                out.append(.init(rule: "skill-description-truncated", kind: .suggestion, path: path, line: 2, title: "Skill「\(name)」的说明在列表里会被截断",
                                 detail: "description 加 when_to_use 超过 1,536 字符时，Claude Code 的 Skill 列表会截断后面的部分。", source: Doc.skillsCC))
            }
            if desc.range(of: #"<[A-Za-z/][^>]*>"#, options: .regularExpression) != nil {
                out.append(.init(rule: "skill-description-xml", kind: .problem, path: path, line: 2, title: "Skill「\(name)」的 description 里有 XML 标签",
                                 detail: "description 不能包含 XML 标签。", source: Doc.skills))
            }
            if desc.range(of: #"^(I can|I will|I'm|You can|You should|我可以|我能|我会|你可以)"#, options: [.regularExpression, .caseInsensitive]) != nil {
                out.append(.init(rule: "skill-description-not-third-person", kind: .suggestion, path: path, line: 2, title: "Skill「\(name)」的 description 用了第一或第二人称",
                                 detail: "description 会放进系统提示词，用第三人称写（「处理 X……」），Claude 更容易找到它。", quote: [String(desc.prefix(80))], source: Doc.skills))
            }
        }
        let lines = text.components(separatedBy: "\n")
        let body = lines.count - start
        if body >= 500 {
            out.append(.init(rule: "skill-body-too-long", kind: .suggestion, path: path, line: start + 1, title: "Skill「\(name)」正文有 \(body) 行",
                             detail: "官方建议 SKILL.md 正文少于 500 行。把细节拆到参考文件里，SKILL.md 只留概要和指向。", source: Doc.skills))
        }
        if let i = lines.indices.dropFirst(start).first(where: { lines[$0].range(of: #"\b[A-Za-z0-9_]+\\[A-Za-z0-9_]+\.[A-Za-z]{1,4}\b"#, options: .regularExpression) != nil
            // Instructions meant for Windows are allowed their own paths.
            && lines[$0].range(of: #"(?i)powershell|\.ps1|cmd\.exe|windows|\b[A-Z]:\\"#, options: .regularExpression) == nil }) {
            out.append(.init(rule: "skill-windows-paths", kind: .suggestion, path: path, line: i + 1, title: "Skill「\(name)」里有反斜杠路径",
                             detail: "路径一律用 /，反斜杠在 macOS 和 Linux 上会出错。", quote: [lines[i].trimmingCharacters(in: .whitespaces)], source: Doc.skills))
        }
        return out
    }

    // MARK: Wording

    /// Phrases the prompting guide says now backfire. Emphasis is only flagged when it piles up.
    static func wording(_ path: String, _ text: String, skipFrontmatter: Bool) -> [Finding] {
        var out: [Finding] = []
        let lines = text.components(separatedBy: "\n")
        let first = skipFrontmatter ? (frontmatter(text)?.bodyStart ?? 0) : 0
        var inCode = false
        var shouting: [(Int, String)] = []
        let phrases: [(String, String, String, String, String)] = [
            ("over-prompting-triggers", #"(?i)\b(if|when) in doubt,? use\b|拿不准.{0,4}就用|如有疑问.{0,4}就?用"#, "「拿不准就用某工具」会让它过度触发",
             "这类说法会让新模型过度使用那个工具。说清楚什么情况下该用即可。", Doc.prompting),
            ("anti-laziness", #"(?i)don'?t be lazy|do not be lazy|keep going until|loop until (it'?s )?done|不要偷懒|别偷懒"#, "催它「别偷懒」",
             "这类话更容易让它过度工作，而不是解决停滞。", Doc.practices),
            ("think-phrases", #"(?i)\bthink (really )?hard(er)?\b|\bbe thorough\b"#, "用「think hard」之类的话加大力度",
             "思考深度现在由 effort 设置控制，这类话起不到预期作用。", Doc.practices),
        ]
        var hit = Set<String>()
        for (i, l) in lines.enumerated() where i >= first {
            if l.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inCode.toggle(); continue }
            if inCode { continue }
            if l.range(of: #"\b(IMPORTANT|CRITICAL|YOU MUST|MUST|NEVER|ALWAYS)\b"#, options: .regularExpression) != nil { shouting.append((i, l)) }
            for (rule, re, title, detail, src) in phrases where !hit.contains(rule) && l.range(of: re, options: .regularExpression) != nil {
                hit.insert(rule)
                out.append(.init(rule: rule, kind: .suggestion, path: path, line: i + 1, title: title, detail: detail,
                                 quote: [l.trimmingCharacters(in: .whitespaces)], source: src))
            }
        }
        if shouting.count >= 4 {
            out.append(.init(rule: "emphasis-caps", kind: .suggestion, path: path, line: shouting[0].0 + 1,
                             title: "有 \(shouting.count) 处 IMPORTANT / MUST / NEVER 这样的强调",
                             detail: "强调堆得太多，Claude 反而会过度执行这些规则。把「CRITICAL: You MUST…」改成平实的「Use … when …」，并说明原因。",
                             quote: shouting.prefix(4).map { $0.1.trimmingCharacters(in: .whitespaces) }, source: Doc.prompting))
        }
        return out
    }
}
