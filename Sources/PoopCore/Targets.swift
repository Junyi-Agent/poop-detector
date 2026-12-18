import Foundation

public enum Category: String, Codable, CaseIterable, Sendable {
    case hook, skill, plugin, mcp, prompt, env, shell, startup

    public var title: String {
        switch self {
        case .hook: "Hook"
        case .skill: "Skill"
        case .plugin: "插件"
        case .mcp: "MCP"
        case .prompt: "提示词"
        case .env: "环境变量"
        case .shell: "Shell 配置"
        case .startup: "开机启动"
        }
    }
    /// "2 个 Hook", "3 个插件": a space only before Latin letters.
    public func counted(_ n: Int) -> String { "\(n) 个" + noun }
    public var noun: String { self == .startup ? "开机启动项" : (title.first!.isASCII ? " " : "") + title }
}

/// One thing we watch: a config file, a text file, or a directory whose direct children matter.
public struct Target: Hashable, Sendable {
    public enum Kind: Sendable { case json, toml, text, dir }
    public let path: String
    public let kind: Kind
    public let category: Category
}

/// Decides which paths matter. Classification is purely by name, so the root helper
/// and the app agree without sharing state.
public struct TargetRules: Sendable {
    /// Bump when coverage grows, so newly covered old files are absorbed instead of reported.
    public static let version = 2

    public let home: String
    public let systemDirs: [String]

    public init(home: String, systemDirs: [String] = ["/Library/LaunchAgents", "/Library/LaunchDaemons"]) {
        self.home = home
        self.systemDirs = systemDirs
    }

    static let homeFiles: [String: (Target.Kind, Category)] = [
        ".zshrc": (.text, .shell), ".zshenv": (.text, .shell), ".zprofile": (.text, .shell),
        ".zlogin": (.text, .shell), ".zlogout": (.text, .shell), ".bashrc": (.text, .shell),
        ".bash_profile": (.text, .shell), ".bash_login": (.text, .shell), ".profile": (.text, .shell),
        ".gitconfig": (.text, .shell), ".claude.json": (.json, .mcp), ".mcp.json": (.json, .mcp),
    ]

    /// Names recognised directly inside any agent home (~/.foo, ~/.config/foo, ...).
    static let agentEntries: [String: (Target.Kind, Category)] = [
        "settings.json": (.json, .hook), "settings.local.json": (.json, .hook), "hooks.json": (.json, .hook),
        "config.json": (.json, .mcp), "config.toml": (.toml, .mcp),
        "mcp.json": (.json, .mcp), ".mcp.json": (.json, .mcp), "mcp-config.json": (.json, .mcp),
        "mcp_config.json": (.json, .mcp), "mcp_settings.json": (.json, .mcp), ".claude.json": (.json, .mcp),
        "opencode.json": (.json, .plugin), "opencode.jsonc": (.json, .plugin),
        "CLAUDE.md": (.text, .prompt), "AGENTS.md": (.text, .prompt), "AGENTS.override.md": (.text, .prompt),
        "GEMINI.md": (.text, .prompt), "QWEN.md": (.text, .prompt), "copilot-instructions.md": (.text, .prompt),
        "skills": (.dir, .skill), "hooks": (.dir, .hook), "commands": (.dir, .prompt),
        "agents": (.dir, .prompt), "rules": (.dir, .prompt), "prompts": (.dir, .prompt),
        "output-styles": (.dir, .prompt),
    ]

    /// Dot directories that are not agents, or are far too busy to be useful.
    static let ignoredHomes: Set<String> = [
        ".Trash", ".cache", ".npm", ".nvm", ".ssh", ".docker", ".git", ".cargo", ".rustup", ".bun",
        ".local", ".config", ".orbstack", ".kube", ".gem", ".cocoapods", ".zsh_sessions", ".swiftpm", ".DS_Store",
        ".oh-my-dotfiles",
    ]

    /// Directories whose children are each a complete agent home.
    static let homeContainers = [".kettu/agents"]

    /// Agent homes nested deeper than one level, relative to $HOME.
    static let nestedHomes = [
        ".codeium/windsurf", ".pi/agent", ".gemini/antigravity", ".gemini/antigravity-cli", ".gemini/config",
        ".snowflake/cortex", ".tabnine/agent",
    ]

    /// Exact extra paths, relative to $HOME.
    static let extras: [String: (Target.Kind, Category)] = [
        "Library/LaunchAgents": (.dir, .startup),
        "Library/Application Support/Claude/claude_desktop_config.json": (.json, .mcp),
        "Library/Application Support/Code/User/mcp.json": (.json, .mcp),
        "Library/Application Support/Code/User/settings.json": (.json, .mcp),
        "Library/Application Support/Cursor/User/mcp.json": (.json, .mcp),
        "Library/Application Support/Cursor/User/settings.json": (.json, .mcp),
        ".claude/plugins/installed_plugins.json": (.json, .plugin),
        ".claude/plugins/known_marketplaces.json": (.json, .plugin),
        ".config/opencode/plugin": (.dir, .plugin),
        ".config/opencode/plugins": (.dir, .plugin),
        ".gemini/extensions": (.dir, .plugin),
        ".qwen/extensions": (.dir, .plugin),
        ".config/fish/config.fish": (.text, .shell),
        ".config/fish/conf.d": (.dir, .shell),
    ]

    /// The target that `path` is, or is inside of.
    public func target(for path: String) -> Target? {
        for dir in systemDirs where path == dir || path.hasPrefix(dir + "/") {
            return Target(path: dir, kind: .dir, category: .startup)
        }
        guard path.hasPrefix(home + "/") else { return nil }
        let rel = String(path.dropFirst(home.count + 1))
        guard rel.hasPrefix(".") || rel.hasPrefix("Library/") else { return nil }

        for (extra, spec) in Self.extras {
            if rel == extra || (spec.0 == .dir && rel.hasPrefix(extra + "/")) { return make(extra, spec) }
        }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.count == 1 {
            return Self.homeFiles[parts[0]].map { make(parts[0], $0) }
        }
        for nested in Self.nestedHomes where rel.hasPrefix(nested + "/") {
            return entry(in: nested, parts: Array(parts.dropFirst(nested.split(separator: "/").count)))
        }
        for box in Self.homeContainers where rel == box || rel.hasPrefix(box + "/") {
            let depth = box.split(separator: "/").count
            guard parts.count > depth + 1 else { return nil }
            return entry(in: box + "/" + parts[depth], parts: Array(parts.dropFirst(depth + 1)))
        }
        if parts[0] == ".config", parts.count >= 3 {
            return entry(in: ".config/" + parts[1], parts: Array(parts.dropFirst(2)))
        }
        guard parts[0].hasPrefix("."), !Self.ignoredHomes.contains(parts[0]) else { return nil }
        return entry(in: parts[0], parts: Array(parts.dropFirst()))
    }

    private func entry(in agentHome: String, parts: [String]) -> Target? {
        guard let first = parts.first, let spec = Self.agentEntries[first] else { return nil }
        if spec.0 != .dir && parts.count > 1 { return nil }
        return make(agentHome + "/" + first, spec)
    }

    private func make(_ rel: String, _ spec: (Target.Kind, Category)) -> Target {
        Target(path: home + "/" + rel, kind: spec.0, category: spec.1)
    }

    /// Every target that exists right now.
    public func discover() -> [Target] {
        let fm = FileManager.default
        var homes: [String] = Self.nestedHomes
        for name in (try? fm.contentsOfDirectory(atPath: home)) ?? []
        where name.hasPrefix(".") && !Self.ignoredHomes.contains(name) { homes.append(name) }
        for name in (try? fm.contentsOfDirectory(atPath: home + "/.config")) ?? [] { homes.append(".config/" + name) }

        for box in Self.homeContainers {
            for name in (try? fm.contentsOfDirectory(atPath: home + "/" + box)) ?? [] { homes.append(box + "/" + name) }
        }

        var candidates = Set<String>(systemDirs)
        Self.homeFiles.keys.forEach { candidates.insert(home + "/" + $0) }
        Self.extras.keys.forEach { candidates.insert(home + "/" + $0) }
        for h in homes {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: home + "/" + h, isDirectory: &isDir), isDir.boolValue else { continue }
            for name in Self.agentEntries.keys { candidates.insert("\(home)/\(h)/\(name)") }
        }
        return candidates.compactMap { path in
            guard fm.fileExists(atPath: path) || isSymlink(path), let t = target(for: path), t.path == path else { return nil }
            return t
        }.sorted { $0.path < $1.path }
    }
}

func isSymlink(_ path: String) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
}

public func realPath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
}

/// Rules plus symlink aliases: the kernel reports a dotfile-managed ~/.zshrc under its real location.
public struct TargetIndex: Sendable {
    public let rules: TargetRules
    public private(set) var targets: [Target]
    private var aliases: [(real: String, target: Target)]

    public init(rules: TargetRules) {
        self.rules = rules
        targets = rules.discover()
        aliases = targets.compactMap { t in
            let r = realPath(t.path)
            return r == t.path ? nil : (r, t)
        }
    }

    public var aliasRoots: [String] {
        aliases.map { $0.target.kind == .dir ? $0.real : ($0.real as NSString).deletingLastPathComponent }
    }

    /// The target and the path as seen through it (real locations are mapped back).
    public func match(_ path: String) -> (target: Target, path: String)? {
        for (real, t) in aliases {
            if path == real { return (t, t.path) }
            if t.kind == .dir && path.hasPrefix(real + "/") { return (t, t.path + path.dropFirst(real.count)) }
        }
        return rules.target(for: path).map { ($0, path) }
    }
}
