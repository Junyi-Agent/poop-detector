import Darwin
import Foundation

public struct Proc: Codable, Hashable, Sendable {
    public var pid: Int32
    public var path: String
    public var args: [String]
    public var signingID: String?
    public var teamID: String?
    public init(pid: Int32, path: String, args: [String] = [], signingID: String? = nil, teamID: String? = nil) {
        self.pid = pid; self.path = path; self.args = args; self.signingID = signingID; self.teamID = teamID
    }
}

/// One filesystem write seen by the root helper. chain[0] wrote; the rest are its ancestors.
public struct ActorEvent: Codable, Sendable {
    public var time: Date
    public var path: String
    public var op: String
    public var chain: [Proc]
    public init(time: Date, path: String, op: String, chain: [Proc]) {
        self.time = time; self.path = path; self.op = op; self.chain = chain
    }
}

public struct Culprit: Codable, Hashable, Sendable {
    public var key: String      // stable identity for trust/block rules
    public var label: String
    public var detail: String
    public var confirmed: Bool  // true: reported by the kernel. false: a guess from content

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]
    private static let interpreters: Set<String> = ["node", "bun", "deno", "ruby", "perl", "osascript", "php"]
    private static let utilities: Set<String> = [
        "cp", "mv", "ln", "rm", "tee", "sed", "touch", "install", "mkdir", "rsync", "ditto", "cat", "awk", "gawk",
        "env", "sudo", "xargs", "unzip", "tar", "bsdtar", "git", "curl", "jq", "find", "chmod", "login",
    ]

    /// Names who is responsible, not merely which binary called write(): `cp` run by an
    /// installer is the installer, `node foo.js` is foo.js.
    public static func resolve(_ chain: [Proc]) -> Culprit? {
        guard let writer = chain.first else { return nil }
        let detail = chain.prefix(6).map(describe).joined(separator: " ← ")
        func made(_ key: String, _ label: String) -> Culprit { Culprit(key: key, label: label, detail: detail, confirmed: true) }

        for p in chain {
            let name = (p.path as NSString).lastPathComponent
            let args = Array(p.args.dropFirst())
            if shells.contains(name) {
                if let script = args.first(where: { !$0.hasPrefix("-") }), !args.contains(where: { $0.hasPrefix("-") && $0.contains("c") && !$0.hasPrefix("--") }) {
                    return made("script:" + script, program(script))
                }
                let isCommandString = args.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }
                if !isCommandString && !p.args.isEmpty {
                    let host = chain.compactMap { appName($0.path) }.last
                    return made("terminal", "你在终端里手动操作" + (host.map { "（\($0)）" } ?? ""))
                }
                continue
            }
            if utilities.contains(name) { continue }
            if interpreters.contains(name) || name.lowercased().hasPrefix("python") {
                if let script = args.first(where: { !$0.hasPrefix("-") }) { return made("script:" + normalise(script), program(script)) }
                if let app = appName(p.path) { return made("app:" + app, app) }
                return made("exe:" + p.path, name)
            }
            if let app = appName(p.path) { return made("app:" + app, app) }
            if let team = p.teamID, !team.isEmpty, let sid = p.signingID { return made("sig:\(team):\(sid)", friendly(sid, p.path)) }
            if p.path == "/sbin/launchd" { break }
            return made("exe:" + normalise(p.path), name)
        }
        return made("exe:" + writer.path, (writer.path as NSString).lastPathComponent)
    }

    private static func friendly(_ signingID: String, _ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.first?.isNumber == true ? signingID : name  // ~/.local/share/claude/versions/2.1.0
    }

    /// Version numbers in paths would make a trust rule expire at every update.
    static func normalise(_ path: String) -> String {
        path.replacingOccurrences(of: #"/v?\d+(\.\d+)+[^/]*"#, with: "/*", options: .regularExpression)
            .replacingOccurrences(of: #"/_npx/[^/]+"#, with: "/_npx/*", options: .regularExpression)
    }

    /// The outermost .app bundle in a path.
    public static func appName(_ path: String) -> String? {
        path.components(separatedBy: "/").first { $0.hasSuffix(".app") && $0.count > 4 }.map { String($0.dropLast(4)) }
    }

    static func program(_ script: String) -> String {
        if let app = appName(script) { return app }
        let parts = script.components(separatedBy: "/")
        if let i = parts.lastIndex(of: "node_modules"), i + 1 < parts.count {
            if parts[i + 1].hasPrefix("@"), i + 2 < parts.count { return parts[i + 1] + "/" + parts[i + 2] }
            if parts[i + 1] == ".bin", i + 2 < parts.count { return parts[i + 2] }
            return parts[i + 1]
        }
        return parts.last ?? script
    }

    private static func describe(_ p: Proc) -> String {
        let args = p.args.dropFirst().joined(separator: " ")
        let name = appName(p.path) ?? (p.path as NSString).lastPathComponent
        return String(Redact.text(args.isEmpty ? name : "\(name) \(args)").prefix(160)) + " [\(p.pid)]"
    }

    /// Who probably owns this content. Only ever a guess.
    public static func clue(_ text: String) -> String? {
        if let r = text.range(of: #"/[^/"']+\.app(?=/|$|"|')"#, options: .regularExpression) { return String(text[r].dropFirst().dropLast(4)) }
        if let r = text.range(of: #"(?i)(added|managed|installed|generated|created) by [^\n:,;(]{2,40}"#, options: .regularExpression) {
            return text[r].components(separatedBy: " by ").last?.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        }
        if let r = text.range(of: #">>> [\w .-]+"#, options: .regularExpression) {
            return text[r].dropFirst(4).split(separator: " ").first.map(String.init)
        }
        if let r = text.range(of: #"node_modules/(@[^/\s"]+/)?[^/\s"]+"#, options: .regularExpression) {
            return String(text[r].dropFirst("node_modules/".count))
        }
        let boring = shells.union(interpreters).union(utilities).union(["npx", "bunx", "uvx", "python3", "python", "exec", "-c", "-y"])
        let words = text.split(whereSeparator: { " \t\"'".contains($0) }).map(String.init)
        for raw in words where raw.contains("/") && !raw.contains("/dev/") && !raw.contains("://") {
            var word = (raw as NSString).lastPathComponent
            if word.range(of: #"^(index|main|server|cli|hook|run)\.\w+$"#, options: .regularExpression) != nil {
                word = ((raw as NSString).deletingLastPathComponent as NSString).lastPathComponent
            }
            if !boring.contains(word), word.count > 1 { return word }
        }
        // `sh -c 'tool subcommand'`: the first word that is not plumbing.
        if let r = text.range(of: #"-c\s+['"]\s*[\w.-]+"#, options: .regularExpression),
           let tool = text[r].split(whereSeparator: { " '\"".contains($0) }).last.map(String.init), !boring.contains(tool) { return tool }
        return nil
    }
}

// MARK: - eslogger

/// Turns eslogger JSON lines into ActorEvents. Man page says the format is not API,
/// so paths are collected by shape rather than by one exact schema.
public final class ESLogParser {
    private let match: (String) -> Bool
    private let homeNeedles: [Data]
    private var procs: [Int32: (proc: Proc, ppid: Int32)] = [:]
    private var recent: [String: Date] = [:]
    private var lastSeq: UInt64?
    public private(set) var dropped: UInt64 = 0

    public init(home: String, systemDirs: [String], match: @escaping (String) -> Bool) {
        self.match = match
        homeNeedles = ([home + "/"] + systemDirs).flatMap { p in
            [Data(p.utf8), Data(p.replacingOccurrences(of: "/", with: "\\/").utf8)]
        }
    }

    private static let execMark = Data(#""exec":{"#.utf8)
    private static let closeMark = Data(#""close":{"#.utf8)
    private static let unmodified = Data(#""modified":false"#.utf8)

    public func parse(_ line: Data, now: Date = Date()) -> [ActorEvent] {
        let isExec = line.range(of: Self.execMark) != nil
        if !isExec {
            // The great majority of lines end here, before any JSON decoding.
            if line.range(of: Self.closeMark) != nil, line.range(of: Self.unmodified) != nil { return [] }
            guard homeNeedles.contains(where: { line.range(of: $0) != nil }) else { return [] }
        }
        guard let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let event = root["event"] as? [String: Any], let op = event.keys.first,
              let body = event[op] as? [String: Any], let process = root["process"] as? [String: Any] else { return [] }

        if op == "exec" {
            if let target = body["target"] as? [String: Any], var (p, ppid) = Self.proc(target) {
                p.args = (body["args"] as? [String] ?? []).prefix(24).map { String($0.prefix(300)) }
                if procs.count > 20_000 { procs.removeAll() }
                procs[p.pid] = (p, ppid)
            }
            return []
        }
        if op == "close", (body["modified"] as? Bool) != true, (body["modified"] as? Int) != 1 { return [] }
        let paths = Set(Self.paths(body, skipSource: op != "rename")).filter(match)
        guard !paths.isEmpty, let (writer, ppid) = Self.proc(process) else { return [] }
        let chain = ancestry(writer, ppid)
        return paths.sorted().compactMap { path in
            let key = "\(writer.pid) \(path)"
            if let t = recent[key], now.timeIntervalSince(t) < 1 { return nil }
            if recent.count > 5000 { recent.removeAll() }
            recent[key] = now
            return ActorEvent(time: now, path: path, op: op, chain: chain)
        }
    }

    /// Counts events the kernel discarded because we were too slow.
    public func noteSequence(_ line: Data) {
        guard let r = line.range(of: Data(#""global_seq_num":"#.utf8)) else { return }
        var n: UInt64 = 0
        for c in line[r.upperBound...] { guard c >= 48, c <= 57 else { break }; n = n &* 10 &+ UInt64(c - 48) }
        if let last = lastSeq, n > last + 1 { dropped += n - last - 1 }
        lastSeq = n
    }

    private func ancestry(_ writer: Proc, _ ppid: Int32) -> [Proc] {
        var first = writer
        if let known = procs[writer.pid], known.proc.path == writer.path { first.args = known.proc.args }
        if first.args.isEmpty { first.args = LiveProc.args(writer.pid) }
        var chain = [first], next = ppid
        while next > 1, chain.count < 12, !chain.contains(where: { $0.pid == next }) {
            if let (p, pp) = procs[next] { chain.append(p); next = pp }
            else if let (p, pp) = LiveProc.info(next) { chain.append(p); next = pp }
            else { break }
        }
        return chain
    }

    private static func proc(_ d: [String: Any]) -> (Proc, Int32)? {
        guard let pid = (d["audit_token"] as? [String: Any])?["pid"] as? Int,
              let path = (d["executable"] as? [String: Any])?["path"] as? String else { return nil }
        return (Proc(pid: Int32(pid), path: path, signingID: d["signing_id"] as? String, teamID: d["team_id"] as? String),
                Int32(d["ppid"] as? Int ?? 0))
    }

    private static func paths(_ any: Any, skipSource: Bool) -> [String] {
        guard let d = any as? [String: Any] else { return [] }
        if let p = d["path"] as? String { return [p] }
        func dirPath(_ k: String) -> String? { (d[k] as? [String: Any])?["path"] as? String }
        var out: [String] = []
        if let dir = dirPath("dir"), let f = d["filename"] as? String { out.append(dir + "/" + f) }
        if let dir = dirPath("target_dir"), let f = (d["target_name"] ?? d["target_filename"]) as? String { out.append(dir + "/" + f) }
        for (k, v) in d where !["dir", "target_dir", "parent_dir"].contains(k) && !(skipSource && k == "source") {
            out += paths(v, skipSource: skipSource)
        }
        return out
    }
}

public enum LiveProc {
    public static func info(_ pid: Int32) -> (Proc, Int32)? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return (Proc(pid: pid, path: String(cString: buf), args: args(pid)), Int32(bsd.pbi_ppid))
    }

    static func args(_ pid: Int32) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        // Stop at argc: what follows is the environment, which holds secrets.
        return buf[i..<size].split(separator: 0, maxSplits: argc, omittingEmptySubsequences: false).prefix(min(argc, 24))
            .map { String(decoding: $0.prefix(300), as: UTF8.self) }
    }
}

// MARK: - Helper channel

public struct HelperStatus: Codable, Sendable {
    public enum State: String, Codable, Sendable { case running, noFullDiskAccess, failed }
    public var state: State
    public var message: String
    public var updated: Date
    public var dropped: UInt64
    public init(state: State, message: String, updated: Date, dropped: UInt64) {
        self.state = state; self.message = message; self.updated = updated; self.dropped = dropped
    }
}

public enum HelperPaths {
    public static let dir = "/Library/Application Support/PoopDetector"
    public static let label = "local.poopdetector.helper"
    public static let binary = "/Library/PrivilegedHelperTools/local.poopdetector.helper"
    public static let plist = "/Library/LaunchDaemons/local.poopdetector.helper.plist"
}

final class HelperLog {
    let dir: String
    private var offset: UInt64 = 0
    private var tail = Data()
    private(set) var events: [ActorEvent] = []
    init(dir: String) { self.dir = dir }

    var status: HelperStatus? {
        guard let d = FileManager.default.contents(atPath: dir + "/status.json"),
              let s = try? JSONDecoder().decode(HelperStatus.self, from: d) else { return nil }
        guard Date().timeIntervalSince(s.updated) < 60 else {
            return HelperStatus(state: .failed, message: "助手没有在运行", updated: s.updated, dropped: s.dropped)
        }
        return s
    }

    func refresh() {
        guard let h = FileHandle(forReadingAtPath: dir + "/events.jsonl") else { return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < offset { offset = 0; tail = Data() }
        guard size > offset, (try? h.seek(toOffset: offset)) != nil, let new = try? h.readToEnd() else { return }
        offset += UInt64(new.count)
        tail.append(new)
        let decoder = JSONDecoder()
        while let nl = tail.firstIndex(of: 10) {
            if let e = try? decoder.decode(ActorEvent.self, from: tail[tail.startIndex..<nl]) { events.append(e) }
            tail.removeSubrange(tail.startIndex...nl)
        }
        if events.count > 5000 { events.removeFirst(events.count - 5000) }
    }
}
