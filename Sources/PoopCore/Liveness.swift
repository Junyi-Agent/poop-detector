import Foundation

/// Spots leftovers: links and commands that point at something no longer on disk.
/// Only says "missing" when the system says so; anything unclear counts as fine.
enum Liveness {
    /// What a config item needs but cannot find.
    static func missing(_ item: ConfigItem, home: String) -> String? {
        if item.category == .plugin {
            let name = item.id.hasPrefix("plugin:") ? String(item.id.dropFirst(7)) : ""
            return name.hasPrefix("/") && gone(name) ? name : nil
        }
        guard item.category == .hook || item.category == .mcp else { return nil }
        var text = item.evidence
        if let r = text.range(of: #"(command|notify)\s*=\s*"#, options: .regularExpression) { text = String(text[r.upperBound...]) }
        else if item.category == .mcp, let name = item.id.components(separatedBy: ":").last, text.hasPrefix(name + " ") { text.removeFirst(name.count + 1) }
        return missing(inCommand: text, home: home)
    }

    /// The first program or script in a shell command that does not exist. Plain data paths are ignored:
    /// a log file that is not there yet is normal.
    static func missing(inCommand text: String, home: String) -> String? {
        let chars = Array(text)
        var i = 0, first = true
        while i < chars.count {
            let before: Character? = i == 0 ? nil : chars[i - 1]
            let starts = before == nil || " \t\n\"'[(=;|&".contains(before!)
            let rest = String(chars[i...].prefix(6))
            guard starts, rest.hasPrefix("/") || rest.hasPrefix("~/") || rest.hasPrefix("$HOME/") else {
                if !" \t\n\"'[(".contains(chars[i]) { first = false }
                i += 1
                continue
            }
            var end = i, path: String
            if let q = before, q == "\"" || q == "'" {
                while end < chars.count, chars[end] != q { end += 1 }
                path = expand(String(chars[i..<end]), home)
            } else {
                func stop(_ from: Int) -> Int { chars[from...].firstIndex { " \t\n\"';|&<>),]".contains($0) } ?? chars.count }
                end = stop(i)
                path = expand(String(chars[i..<end]), home)
                // MCP commands are joined without quotes, so a space may belong to the path.
                var longer = end
                while gone(path), longer < chars.count, chars[longer] == " " {
                    longer = stop(longer + 1)
                    let candidate = expand(String(chars[i..<longer]), home)
                    if !gone(candidate) { path = candidate; end = longer }
                }
            }
            if first || isProgram(path), gone(path) { return path }
            first = false
            i = max(end, i + 1)
        }
        return nil
    }

    private static func expand(_ p: String, _ home: String) -> String {
        p.hasPrefix("~/") ? home + p.dropFirst(1) : p.hasPrefix("$HOME/") ? home + p.dropFirst(5) : p
    }

    private static func isProgram(_ p: String) -> Bool {
        p.contains(".app/") || p.contains("/bin/")
            || ["js", "mjs", "cjs", "ts", "py", "sh", "rb", "pl"].contains((p as NSString).pathExtension)
    }

    /// True only for a definite "no such file": no permission, unmounted disks and unexpanded variables are not proof.
    static func gone(_ path: String) -> Bool {
        if path.hasPrefix("/Volumes/") || path.contains(where: { "$*{}•`".contains($0) }) { return false }
        var s = stat()
        guard stat(path, &s) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }
}
