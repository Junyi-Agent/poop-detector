import Foundation

/// Where a skill lives and, as far as the disk can tell, who put it there.
public struct Provenance: Sendable, Equatable {
    public var location: String            // the path the agent reads
    public var target: String?             // where the files really are, when `location` is a link
    public var alsoAt: [String] = []       // other skill folders linking to the same files
    public var born: Date?                 // when it appeared at `location`
    public var installer: String?          // short name: "rex", "TermCanvas", "Codex 自带"…
    public var how: String?                // the evidence, in one sentence
    public var uninstall: String?          // the installer's own way to remove it, when it says
    public var hint: String?               // a guess from the folder's shape, when nothing names the installer
}

/// One session that wrote the skill's files.
public struct CreatedBy: Sendable, Equatable {
    public var agent: AgentKind
    public var file: String
    public var date: Date
    public var cwd: String?
    public var command: String
}

public enum ProvenanceFinder {
    /// Cheap checks only: the folder, its link, its own header, lists other tools keep beside it.
    public static func quick(_ path: String, home: String) -> Provenance {
        let fm = FileManager.default
        let name = (path as NSString).lastPathComponent
        let real = realPath(path)
        // Only the folder itself being a link counts; a linked parent such as a dotfiles ~/.codex is not news here.
        let linked = (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
        var p = Provenance(location: path, target: linked ? real : nil, born: birth(path))
        let dirs = [home + "/.claude/skills", home + "/.codex/skills", home + "/.agents/skills"]
        p.alsoAt = dirs.map { $0 + "/" + name }.filter { $0 != path && fm.fileExists(atPath: $0) && realPath($0) == real }

        if path.contains("/.system/") || real.contains("/.system/") {
            p.installer = "Codex 自带"; p.how = "在 Codex 的 .system 目录里，随 Codex 一起安装。"
            return p
        }
        // "Installed by "rex skill setup". Remove it with "rex skill remove"."
        let head = (fm.contents(atPath: real + "/SKILL.md")).map { String(decoding: $0.prefix(4000), as: UTF8.self) } ?? ""
        if let m = head.firstMatch(of: #/[Ii]nstalled by [“"]?([^”".\n]+)[”"]?/#) {
            let cmd = String(m.1).trimmingCharacters(in: .whitespaces)
            p.installer = cmd.components(separatedBy: " ")[0]
            p.how = "SKILL.md 里写着：由「\(cmd)」安装。"
            if let r = head.firstMatch(of: #/[Rr]emove it with [“"]?([^”".\n]+)[”"]?/#) { p.uninstall = String(r.1) }
            return p
        }
        // A list another tool keeps next to the skills it put there, e.g. .termcanvas-skills.json.
        for dir in Set([(path as NSString).deletingLastPathComponent, (real as NSString).deletingLastPathComponent]) {
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix(".") && f.hasSuffix(".json") {
                guard let d = fm.contents(atPath: dir + "/" + f),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                let listed = (o["skills"] as? [String]) ?? (o["skills"] as? [String: Any]).map { Array($0.keys) } ?? []
                guard listed.contains(name) else { continue }
                let token = f.dropFirst().replacingOccurrences(of: ".json", with: "")
                    .replacingOccurrences(of: "-skills", with: "").replacingOccurrences(of: "skill-lock", with: "skills")
                p.installer = appNamed(token) ?? token
                p.how = "列在同目录的 \(f) 里，这是 \(p.installer!) 记录自己装了哪些 Skill 的文件。"
                return p
            }
        }
        if let t = p.target {
            if let r = t.range(of: ".app/") {
                p.installer = ((t[..<r.lowerBound]) as NSString).lastPathComponent
                p.how = "链接到 \(p.installer!).app 里面。"
                return p
            }
            if let remote = gitRemote(t) {
                p.installer = remote
                p.how = "链接到一个 git 仓库，来自 \(remote)。"
                return p
            }
        }
        if let m = head.firstMatch(of: #/(?m)^\s*author:\s*["']?([^"'\n]+)/#) {
            p.installer = String(m.1); p.how = "SKILL.md 里写的作者。"
        } else if fm.fileExists(atPath: real + "/agents/openai.yaml") {
            p.hint = "带 agents/openai.yaml，是 OpenAI 官方格式的 Skill，通常由 Codex 应用或它的 skill-installer 放进来。"
        }
        return p
    }

    /// The agent session that created the folder, found by when it appeared. Slow: reads a few session logs.
    public static func createdBy(_ path: String, born: Date, home: String) -> CreatedBy? {
        let fm = FileManager.default
        let real = realPath(path)
        // Agents often write ~/… rather than the full path.
        let tilde = [path, real].compactMap { p in [home, realPath(home)].first { p.hasPrefix($0 + "/") }.map { "~" + p.dropFirst($0.count) } }
        let needles = Array(Set([path, real] + tilde))
        let verbs = ["mkdir", "cat >", "Add File:", "\"Write\"", "cp ", "ln -s", "git clone", "mv ", "init_skill", "tee ", "rsync"]
        let calls = ["\"type\":\"custom_tool_call\"", "\"type\":\"function_call\"", "\"type\":\"tool_use\""]
        let installers = ["install-skill", "skill-installer", "skills add", "skill install", "plugin install"]
        let named = "/" + (path as NSString).lastPathComponent
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var candidates: [(String, AgentKind, Date)] = []
        for (sub, agent) in [("/.codex/sessions", AgentKind.codex), ("/.codex/archived_sessions", .codex), ("/.claude/projects", .claude)] {
            guard let walk = fm.enumerator(at: URL(fileURLWithPath: realPath(home + sub)),
                                           includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey]) else { continue }
            for case let u as URL in walk where u.path.hasSuffix(".jsonl") || u.path.hasSuffix(".jsonl.zst") {
                guard let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey]),
                      let m = v.contentModificationDate, let made = v.creationDate,
                      m >= born.addingTimeInterval(-60) else { continue }
                // Compressed logs are rewritten later; the start time in the name is the real one.
                let c = started(u.lastPathComponent) ?? made
                guard c <= born.addingTimeInterval(60) else { continue }
                candidates.append((u.path, agent, c))
            }
        }
        // The session that started closest before it is the likeliest author.
        for (file, agent, start) in candidates.sorted(by: { $0.2 > $1.2 }).prefix(40) {
            guard let data = read(file) else { continue }
            var cwd: String?
            for line in data.split(separator: 10, omittingEmptySubsequences: true) {
                let s = String(decoding: line, as: UTF8.self)
                if cwd == nil, let m = s.firstMatch(of: #/"cwd":"([^"]+)"/#) { cwd = String(m.1) }
                // Only the agent's own tool calls count, and only ones made right when the folder appeared.
                // A skill's text quoted in a message mentions its path and "cp" too.
                guard calls.contains(where: s.contains), !s.contains("(file:") else { continue }
                let verb: String
                if needles.contains(where: s.contains), let v = verbs.first(where: s.contains) {
                    verb = v
                } else if let v = installers.first(where: s.contains), s.contains(named) {
                    // Installers take a repo path such as skills/.curated/pdf, not the target folder.
                    verb = v
                } else { continue }
                if let t = s.firstMatch(of: #/"timestamp":"([^"]+)"/#), let d = iso.date(from: String(t.1)),
                   abs(d.timeIntervalSince(born)) > 120 { continue }
                let at = s.range(of: verb)!.lowerBound
                var snippet = String(s[at...].prefix(400))
                for (from, to) in [("\\\\n", " "), ("\\n", " "), ("\\\\\"", "\""), ("\\\"", "\"")] {
                    snippet = snippet.replacingOccurrences(of: from, with: to)
                }
                // Keep the command, not the file body that follows a heredoc.
                if let h = snippet.range(of: "<<") { snippet = String(snippet[..<h.lowerBound]) }
                if let q = snippet.range(of: "\",\"") { snippet = String(snippet[..<q.lowerBound]) }
                snippet = String(snippet.prefix(200)).trimmingCharacters(in: .whitespaces)
                return CreatedBy(agent: agent, file: file, date: start, cwd: cwd, command: Redact.text(snippet))
            }
        }
        return nil
    }

    /// rollout-2026-10-28T19-28-32-….jsonl(.zst), in local time.
    private static func started(_ name: String) -> Date? {
        guard let m = name.firstMatch(of: #/(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2})/#) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f.date(from: String(m.1))
    }

    public static func birth(_ path: String) -> Date? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec))
    }

    private static func read(_ file: String) -> Data? {
        guard file.hasSuffix(".zst") else { return FileManager.default.contents(atPath: file) }
        // Older Codex sessions are compressed. Use zstd when it is installed; otherwise skip them.
        guard let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"].first(where: FileManager.default.isExecutableFile) else { return nil }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: zstd)
        p.arguments = ["-dc", file]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return d
    }

    private static func appNamed(_ token: String) -> String? {
        let key = token.lowercased().replacingOccurrences(of: " ", with: "")
        for dir in ["/Applications", NSHomeDirectory() + "/Applications"] {
            for a in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where a.hasSuffix(".app") {
                let n = String(a.dropLast(4))
                if n.lowercased().replacingOccurrences(of: " ", with: "") == key { return n }
            }
        }
        return nil
    }

    private static func gitRemote(_ path: String) -> String? {
        var dir = path
        for _ in 0..<6 {
            if let c = FileManager.default.contents(atPath: dir + "/.git/config"),
               let m = String(decoding: c, as: UTF8.self).firstMatch(of: #/url\s*=\s*(\S+)/#) {
                return String(m.1).replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "git@", with: "")
                    .replacingOccurrences(of: ".git", with: "").replacingOccurrences(of: ":", with: "/")
            }
            dir = (dir as NSString).deletingLastPathComponent
            if dir == "/" { break }
        }
        return nil
    }
}
