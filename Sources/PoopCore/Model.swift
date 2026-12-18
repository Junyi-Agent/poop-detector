import Foundation

public struct Entry: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case link, file, dir }
    public var kind: Kind
    public var link: String?
    public var fingerprint: String
    public var backup: String?
    static func same(_ a: Entry?, _ b: Entry?) -> Bool { a?.fingerprint == b?.fingerprint && a?.kind == b?.kind }
}

public struct TargetState: Codable, Hashable, Sendable {
    public var exists = false
    public var digest: String?
    public var blob: String?
    public var items: [ConfigItem] = []
    public var entries: [String: Entry] = [:]
    static let absent = TargetState()
}

public struct Change: Codable, Hashable, Sendable, Identifiable {
    public enum Verb: String, Codable, Sendable {
        case added, modified, removed
        public var title: String { switch self { case .added: "新增"; case .modified: "修改"; case .removed: "删除" } }
    }
    public var id: String
    public var verb: Verb
    public var category: Category
    public var summary: String
    public var keyPath: [String] = []
    public var evidence = ""
}

public struct Incident: Codable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pending, kept, trusted, reverted, autoReverted
        public var isReverted: Bool { self == .reverted || self == .autoReverted }
    }
    public var id: UUID
    public var time: Date
    public var path: String
    public var changes: [Change]
    public var diff: [String]
    public var culprits: [Culprit]
    public var offline: Bool
    public var status: Status
    public var note: String?
    var before: TargetState
    var after: TargetState

    public var who: String {
        if culprits.isEmpty { return "不明来源" }
        let names = culprits.map(\.label).joined(separator: "、")
        return culprits[0].confirmed ? names : "疑似 " + names
    }
    public var categories: [Category] { Category.allCases.filter { c in changes.contains { $0.category == c } } }
}

public struct ActorRule: Codable, Hashable, Identifiable, Sendable {
    public enum Action: String, Codable, Sendable { case trust, block }
    public var key: String
    public var label: String
    public var action: Action
    public var id: String { key }
    public init(key: String, label: String, action: Action) { self.key = key; self.label = label; self.action = action }
}

public struct InventoryGroup: Identifiable, Sendable {
    public var category: Category
    public var summary: String
    public var source: String?
    public var paths: [String]
    /// Places where it no longer works, with what is missing there.
    public var dead: [String: String] = [:]
    /// Exactly where it lives, one per path, for removing it.
    public var refs: [ItemRef] = []
    /// Whether each config item behind it is switched off; empty for folder entries and prose.
    public var offs: [Bool] = []
    public var id: String { category.rawValue + summary }
    public var removable: Bool { !refs.isEmpty && refs.allSatisfy(\.removable) }
    /// Has an on/off switch the agent itself honours.
    public var switchable: Bool { refs.contains { $0.supports(.disable) } }
    public var off: Bool { !offs.isEmpty && offs.allSatisfy { $0 } }
}

struct Saved: Codable {
    var rulesVersion = 0
    var baseline: [String: TargetState] = [:]
    var incidents: [Incident] = []
    var rules: [ActorRule] = []
    var lastScan = Date.distantPast
}

/// Blobs, backups and state. Holds copies of config files, so everything is owner-only.
final class Store {
    let dir: String
    private let fm = FileManager.default
    init(dir: String) throws {
        self.dir = dir
        for d in [dir, dir + "/blobs", dir + "/entries", dir + "/quarantine"] {
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    func load() throws -> Saved? {
        guard let d = fm.contents(atPath: dir + "/state.json") else { return nil }
        return try JSONDecoder().decode(Saved.self, from: d)
    }

    func save(_ s: Saved) throws {
        try JSONEncoder().encode(s).write(to: URL(fileURLWithPath: dir + "/state.json"), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dir + "/state.json")
    }

    func putBlob(_ d: Data) -> String? {
        let name = sha(d), path = dir + "/blobs/" + name
        if fm.fileExists(atPath: path) { return name }
        return fm.createFile(atPath: path, contents: d, attributes: [.posixPermissions: 0o600]) ? name : nil
    }
    func blob(_ name: String?) -> Data? { name.flatMap { fm.contents(atPath: dir + "/blobs/" + $0) } }

    /// On APFS copyItem clones, so this costs no real disk space.
    func backUp(_ path: String) -> String? {
        let name = UUID().uuidString
        return (try? fm.copyItem(atPath: path, toPath: dir + "/entries/" + name)) == nil ? nil : name
    }
    func backupPath(_ name: String) -> String { dir + "/entries/" + name }

    /// Nothing is ever deleted on the user's behalf, only moved here.
    func quarantine(_ path: String) throws {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let box = "\(dir)/quarantine/\(f.string(from: Date()))-\(UUID().uuidString.prefix(6))"
        try fm.createDirectory(atPath: box, withIntermediateDirectories: true)
        try Data(path.utf8).write(to: URL(fileURLWithPath: box + "/原位置.txt"))
        try fm.moveItem(atPath: path, toPath: box + "/" + (path as NSString).lastPathComponent)
    }

    func collectGarbage(_ s: Saved) {
        let states = Array(s.baseline.values) + s.incidents.flatMap { [$0.before, $0.after] }
        let blobs = Set(states.compactMap(\.blob)), entries = Set(states.flatMap { $0.entries.values.compactMap(\.backup) })
        for (sub, live) in [("blobs", blobs), ("entries", entries)] {
            for n in (try? fm.contentsOfDirectory(atPath: "\(dir)/\(sub)")) ?? [] where !live.contains(n) {
                try? fm.removeItem(atPath: "\(dir)/\(sub)/\(n)")
            }
        }
    }
}
