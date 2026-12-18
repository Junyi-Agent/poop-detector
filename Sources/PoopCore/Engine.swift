import CoreServices
import Darwin
import Foundation

public struct Snapshot: Sendable {
    public var incidents: [Incident] = []
    public var rules: [ActorRule] = []
    public var helper: HelperStatus?
    public var targetCount = 0
    public init(incidents: [Incident] = [], rules: [ActorRule] = [], helper: HelperStatus? = nil, targetCount: Int = 0) {
        self.incidents = incidents; self.rules = rules; self.helper = helper; self.targetCount = targetCount
    }
}

public struct PoopError: LocalizedError {
    let message: String
    public var errorDescription: String? { message }
    init(_ m: String) { message = m }
}

/// Watches, compares against the baseline, names the culprit, and puts things back.
/// All mutable state lives on `queue`.
public final class Engine: @unchecked Sendable {
    public let rules: TargetRules
    private let store: Store
    private let log: HelperLog
    private var saved: Saved
    private let firstRun: Bool
    private var index: TargetIndex
    private let queue = DispatchQueue(label: "poop.engine", qos: .utility)
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?

    private var dirty: [Target: Date] = [:]   // when each became dirty
    private var lastSeen: [String: Date] = [:]
    private var needsFull = false
    private var firstDirty: Date?
    private var settle: DispatchWorkItem?
    private var retried: Set<String> = []
    private var autoReverts: [String: [Date]] = [:]

    public var onUpdate: (@Sendable (Snapshot) -> Void)?
    public var onPoop: (@Sendable ([Incident]) -> Void)?
    public var quietPeriod: TimeInterval = 1.5
    public let warning: String?

    public init(home: String, storeDir: String, helperDir: String = HelperPaths.dir, systemDirs: [String]? = nil) throws {
        let home = realPath(home)
        rules = systemDirs.map { TargetRules(home: home, systemDirs: $0) } ?? TargetRules(home: home)
        store = try Store(dir: storeDir)
        log = HelperLog(dir: helperDir)
        index = TargetIndex(rules: rules)
        var problem: String?
        var loaded: Saved?
        do { loaded = try store.load() } catch {
            // Keep the unreadable state for inspection rather than overwrite it.
            problem = "基线文件损坏，已重新建立基线；旧文件另存为 state.broken.json"
            try? FileManager.default.moveItem(atPath: store.dir + "/state.json", toPath: store.dir + "/state.broken.json")
        }
        warning = problem
        firstRun = loaded == nil
        saved = loaded ?? Saved()
    }

    // MARK: Lifecycle

    /// First run records the baseline silently. Later runs report what changed while we were away.
    public func start(watch: Bool = true) {
        queue.sync {
            log.refresh()
            let absorbUnknown = firstRun || saved.rulesVersion != TargetRules.version
            if absorbUnknown {
                for t in index.targets where saved.baseline[t.path] == nil { saved.baseline[t.path] = read(t, old: .absent) ?? .absent }
                saved.rulesVersion = TargetRules.version
            }
            if !firstRun { scan(allTargets(), offline: true) }
            finishScan()
            store.collectGarbage(saved)
            if watch { startStream() }
        }
    }

    public func stop() {
        queue.sync {
            if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
            stream = nil
            timer?.cancel()
            settle?.cancel()
        }
    }

    public func scanNow() { queue.sync { index = TargetIndex(rules: rules); scan(allTargets(), offline: false); finishScan() } }
    public func refreshStatus() { queue.async { self.publish() } }

    private func allTargets() -> Set<Target> {
        Set(index.targets).union(saved.baseline.keys.compactMap { rules.target(for: $0) })
    }

    private func startStream() {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let roots = [rules.home] + rules.systemDirs + index.aliasRoots.filter { !$0.hasPrefix(rules.home + "/") }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            let me = Unmanaged<Engine>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self)
            for i in 0..<count { if let p = list[i] as? String { me.saw(p, flags[i]) } }
        }, &ctx, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return }
        // Busy places that can never hold a target.
        FSEventStreamSetExclusionPaths(s, ["Library/Caches", "Library/Containers", "Library/Group Containers", ".cache", ".Trash", ".npm"]
            .map { rules.home + "/" + $0 } as CFArray)
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s

        // Safety net: FSEvents may coalesce or drop under load.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 900, repeating: 900, leeway: .seconds(60))
        t.setEventHandler { [weak self] in self?.needsFull = true; self?.schedule() }
        t.resume()
        timer = t
    }

    private func saw(_ path: String, _ flags: FSEventStreamEventFlags) {
        if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 { needsFull = true; schedule(); return }
        if let (t, _) = index.match(path) {
            if dirty[t] == nil { dirty[t] = Date() }
            schedule()
        } else if flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0,
                  flags & UInt32(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved) != 0,
                  path.hasPrefix(rules.home + "/."), path.dropFirst(rules.home.count).filter({ $0 == "/" }).count <= 3 {
            needsFull = true  // a whole agent home moved in or out: its children get no events of their own
            schedule()
        }
    }

    /// Wait for a quiet moment so one installer run becomes one report.
    private func schedule() {
        if firstDirty == nil { firstDirty = Date() }
        let waited = Date().timeIntervalSince(firstDirty!)
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        settle = work
        queue.asyncAfter(deadline: .now() + (waited > 6 ? 0 : quietPeriod), execute: work)
    }

    private func flush() {
        var todo = Set(dirty.keys)
        if needsFull { index = TargetIndex(rules: rules); todo.formUnion(allTargets()) }
        dirty = [:]; needsFull = false; firstDirty = nil
        scan(todo, offline: false)
        finishScan()
    }

    // MARK: Compare

    private func scan(_ targets: Set<Target>, offline: Bool) {
        log.refresh()
        let started = Date()
        var fresh: [Incident] = []
        for t in targets.sorted(by: { $0.path < $1.path }) {
            let old = saved.baseline[t.path] ?? .absent
            guard let new = read(t, old: old) else {
                // Unparseable: probably mid-write. Look once more, then leave the baseline alone.
                if retried.insert(t.path).inserted { dirty[t] = Date(); schedule() }
                continue
            }
            retried.remove(t.path)
            let (changes, diff) = compare(t, old, new)
            guard !changes.isEmpty else { saved.baseline[t.path] = new; lastSeen[t.path] = started; continue }

            let since = lastSeen[t.path] ?? saved.lastScan
            let culprits = attribute(t, changes, since: since.addingTimeInterval(-2))
            if culprits.first?.confirmed != true, log.status?.state == .running, retried.insert("who:" + t.path).inserted {
                dirty[t] = Date(); schedule()  // the kernel log can trail FSEvents slightly
                continue
            }
            retried.remove("who:" + t.path)
            saved.baseline[t.path] = new
            lastSeen[t.path] = started
            fresh.append(Incident(id: UUID(), time: started, path: t.path, changes: changes, diff: diff, culprits: culprits,
                                  offline: offline, status: .pending, note: nil, before: old, after: new))
        }
        guard !fresh.isEmpty else { return }
        for i in fresh.indices { applyRules(&fresh[i]) }
        saved.incidents.insert(contentsOf: fresh, at: 0)
        if saved.incidents.count > 500 { saved.incidents.removeLast(saved.incidents.count - 500) }
        let loud = fresh.filter { $0.status != .trusted }
        if !loud.isEmpty { onPoop?(loud) }
    }

    private func finishScan() {
        saved.lastScan = Date()
        persist()
        publish()
    }

    private func persist() {
        do { try store.save(saved) } catch { NSLog("PoopDetector: cannot save state: \(error)") }
    }

    private func publish() {
        onUpdate?(Snapshot(incidents: saved.incidents, rules: saved.rules, helper: log.status, targetCount: index.targets.count))
    }

    /// Rules act only on kernel-confirmed culprits, and only when every writer agrees.
    private func applyRules(_ inc: inout Incident) {
        guard !inc.culprits.isEmpty, inc.culprits.allSatisfy(\.confirmed) else { return }
        let actions = inc.culprits.map { c in saved.rules.first { $0.key == c.key }?.action }
        if actions.allSatisfy({ $0 == .trust }) { inc.status = .trusted; return }
        guard actions.allSatisfy({ $0 == .block }) else { return }
        let path = inc.path
        let recent = (autoReverts[path] ?? []).filter { Date().timeIntervalSince($0) < 60 }
        guard recent.count < 3 else { inc.note = "对方一分钟内反复写回，已停止自动还原，请手动处理"; return }
        autoReverts[path] = recent + [Date()]
        do { try undo(inc); inc.status = .autoReverted } catch { inc.note = "自动还原失败：\(error.localizedDescription)" }
    }

    private func read(_ t: Target, old: TargetState) -> TargetState? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: t.path, isDirectory: &isDir) else { return .absent }
        var s = TargetState(exists: true)
        if t.kind == .dir {
            guard isDir.boolValue else { return .absent }
            guard let names = try? fm.contentsOfDirectory(atPath: t.path) else { return nil }
            for name in names where !name.hasPrefix(".") && name != HelperPaths.label + ".plist" {
                let p = t.path + "/" + name
                guard var e = Self.fingerprint(p) else { continue }
                // Agents keep databases and approval logs next to their prompts.
                if t.category == .prompt, e.kind == .file, !Self.promptTypes.contains((name as NSString).pathExtension.lowercased()) { continue }
                if Entry.same(e, old.entries[name]) { e.backup = old.entries[name]?.backup }
                else if e.kind != .link { e.backup = store.backUp(p) }
                s.entries[name] = e
            }
            return s
        }
        guard !isDir.boolValue else { return .absent }
        guard let data = fm.contents(atPath: t.path) else { return nil }
        guard let items = ConfigParser.items(data, kind: t.kind, path: t.path) else { return nil }
        s.items = items.sorted { $0.id < $1.id }
        s.digest = sha(data)
        if t.kind == .text { s.blob = store.putBlob(data) }
        else if !items.isEmpty {
            // Busy state files: one copy per meaningful change, not one per write.
            if Set(old.items) == Set(items), old.blob != nil { s.blob = old.blob } else { s.blob = store.putBlob(data) }
        }
        return s
    }

    private static let promptTypes: Set<String> = ["md", "mdc", "toml", "json", "yaml", "yml", "txt"]

    static func fingerprint(_ path: String) -> Entry? {
        let fm = FileManager.default
        if let link = try? fm.destinationOfSymbolicLink(atPath: path) {
            return Entry(kind: .link, link: link, fingerprint: "→" + link)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        func one(_ p: String) -> String {
            if let l = try? fm.destinationOfSymbolicLink(atPath: p) { return "→" + l }
            guard let a = try? fm.attributesOfItem(atPath: p), a[.type] as? FileAttributeType == .typeRegular else { return "-" }
            let size = a[.size] as? Int ?? 0
            if size <= 1 << 20, let d = fm.contents(atPath: p) { return sha(d) }
            return "\(size)@\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        guard isDir.boolValue else { return Entry(kind: .file, fingerprint: one(path)) }
        var lines: [String] = []
        let walker = fm.enumerator(atPath: path)
        while let rel = walker?.nextObject() as? String, lines.count < 3000 {
            let name = (rel as NSString).lastPathComponent
            if [".git", "node_modules", "__pycache__", ".venv"].contains(name) { walker?.skipDescendants(); continue }
            if name == ".DS_Store" { continue }
            lines.append(rel + "\t" + one(path + "/" + rel))
        }
        return Entry(kind: .dir, fingerprint: sha(Data(lines.sorted().joined(separator: "\n").utf8)))
    }

    private func compare(_ t: Target, _ old: TargetState, _ new: TargetState) -> ([Change], [String]) {
        let home = rules.home
        switch t.kind {
        case .dir:
            let names = Set(old.entries.keys).union(new.entries.keys).sorted()
            return (names.compactMap { name in
                let a = old.entries[name], b = new.entries[name]
                if Entry.same(a, b) { return nil }
                let link = (b ?? a)?.link.map { " → " + $0.replacingOccurrences(of: home, with: "~") } ?? ""
                return Change(id: name, verb: a == nil ? .added : b == nil ? .removed : .modified, category: t.category,
                              summary: name + link, evidence: (b ?? a)?.link ?? (t.category == .startup ? name : ""))
            }, [])
        case .json, .toml:
            let a = Dictionary(old.items.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
            let b = Dictionary(new.items.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
            return (Set(a.keys).union(b.keys).sorted().compactMap { id in
                let x = a[id], y = b[id]
                guard x?.digest != y?.digest, let i = y ?? x else { return nil }
                // A switch flipped in place is the whole story; say so rather than just "modified".
                let flip = x != nil && y != nil && (x!.off ?? false) != (y!.off ?? false) ? (y!.off == true ? "（停用）" : "（重新启用）") : ""
                return Change(id: id, verb: x == nil ? .added : y == nil ? .removed : .modified, category: i.category,
                              summary: i.summary + flip, keyPath: i.keyPath, evidence: i.evidence)
            }, [])
        case .text:
            if old.exists == new.exists && old.digest == new.digest { return ([], []) }
            let (plus, minus) = Self.lineDiff(text(old), text(new))
            if old.exists && new.exists && plus.isEmpty && minus.isEmpty { return ([], []) }
            let diff = minus.map { "- " + Redact.text($0.1) } + plus.map { "+ " + Redact.text($0.1) }
            let verb: Change.Verb = !old.exists ? .added : !new.exists ? .removed : .modified
            let name = (t.path as NSString).lastPathComponent
            return ([Change(id: name, verb: verb, category: t.category, summary: "\(name)（+\(plus.count) −\(minus.count) 行）",
                            evidence: Redact.text(plus.map(\.1).joined(separator: "\n")))], Array(diff.prefix(200)))
        }
    }

    private func text(_ s: TargetState) -> [String] {
        store.blob(s.blob).map { String(decoding: $0, as: UTF8.self).components(separatedBy: "\n") } ?? []
    }

    static func lineDiff(_ a: [String], _ b: [String]) -> (plus: [(Int, String)], minus: [(Int, String)]) {
        let d = b.difference(from: a)
        return (d.insertions.compactMap { if case let .insert(o, e, _) = $0 { (o, e) } else { nil } },
                d.removals.compactMap { if case let .remove(o, e, _) = $0 { (o, e) } else { nil } })
    }

    private func attribute(_ t: Target, _ changes: [Change], since: Date) -> [Culprit] {
        let wanted = t.kind == .dir ? changes.map { t.path + "/" + $0.id } : [t.path]
        var seen = Set<String>(), out: [Culprit] = []
        for e in log.events.reversed() where e.time >= since {
            guard let p = index.match(e.path)?.path, wanted.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) else { continue }
            if e.chain.first?.path == Bundle.main.executablePath { continue }
            if let c = Culprit.resolve(e.chain), seen.insert(c.key).inserted { out.append(c) }
        }
        if !out.isEmpty { return out }
        let names = Set(changes.filter { $0.verb != .removed }.compactMap { Culprit.clue($0.evidence) })
        return names.sorted().prefix(3).map {
            Culprit(key: "guess:" + $0, label: $0, detail: "根据写入内容推测，不是系统记录", confirmed: false)
        }
    }

    // MARK: User actions

    /// What an action really did: `done` holds only the incidents that succeeded.
    public struct Outcome: Sendable {
        public var done: [UUID] = []
        public var errors: [String] = []
    }

    /// Newest first, so a file written several times is unwound step by step.
    public func revert(_ ids: [UUID]) -> Outcome {
        queue.sync {
            var out = Outcome()
            for i in saved.incidents.indices where ids.contains(saved.incidents[i].id) && !saved.incidents[i].status.isReverted {
                do {
                    try undo(saved.incidents[i])
                    saved.incidents[i].status = .reverted
                    saved.incidents[i].note = nil
                    out.done.append(saved.incidents[i].id)
                }
                catch {
                    saved.incidents[i].note = error.localizedDescription
                    out.errors.append("\((saved.incidents[i].path as NSString).lastPathComponent)：\(error.localizedDescription)")
                }
            }
            persist(); publish()
            return out
        }
    }

    /// Takes a revert back: before and after swapped, oldest first, with the same conflict checks.
    public func restore(_ ids: [UUID]) -> Outcome {
        queue.sync {
            var out = Outcome()
            for i in saved.incidents.indices.reversed() where ids.contains(saved.incidents[i].id) && saved.incidents[i].status.isReverted {
                var inverse = saved.incidents[i]
                swap(&inverse.before, &inverse.after)
                do { try undo(inverse); saved.incidents[i].status = .kept; saved.incidents[i].note = nil; out.done.append(inverse.id) }
                catch { out.errors.append("\((inverse.path as NSString).lastPathComponent)：\(error.localizedDescription)") }
            }
            persist(); publish()
            return out
        }
    }

    public func keep(_ ids: [UUID]) {
        queue.sync {
            for i in saved.incidents.indices where ids.contains(saved.incidents[i].id) { saved.incidents[i].status = .kept }
            persist(); publish()
        }
    }

    /// Takes 保留 back: the story is pending again.
    public func unkeep(_ ids: [UUID]) {
        queue.sync {
            for i in saved.incidents.indices where ids.contains(saved.incidents[i].id) && saved.incidents[i].status == .kept { saved.incidents[i].status = .pending }
            persist(); publish()
        }
    }

    // MARK: Fixes the user applied from a check

    public struct FixRecord: Codable, Identifiable, Sendable {
        public var id: String          // the finding's id
        public var path: String
        public var title: String
        public var time: Date
        var backup: String
        var after: String
    }

    private var fixFile: String { store.dir + "/fixes.json" }
    public func fixes() -> [FixRecord] {
        queue.sync { FileManager.default.contents(atPath: fixFile).flatMap { try? JSONDecoder().decode([FixRecord].self, from: $0) } ?? [] }
    }
    private func saveFixes(_ list: [FixRecord]) throws {
        try JSONEncoder().encode(list).write(to: URL(fileURLWithPath: fixFile), options: .atomic)
    }

    /// Applies one proposed edit, only if the text it was based on is still there exactly once.
    /// The original is kept, and our own write is absorbed so it never shows up as an intrusion.
    public func apply(_ f: Finding) throws -> FixRecord {
        guard let edit = f.edit else { throw PoopError("这一条没有可以直接应用的修改") }
        return try queue.sync {
            let fm = FileManager.default
            guard let current = fm.contents(atPath: f.path) else { throw PoopError("文件已经不在了") }
            var text = String(decoding: current, as: UTF8.self)
            if edit.old.isEmpty {
                if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
                text += edit.new
            } else {
                guard let r = text.range(of: edit.old), text.range(of: edit.old, range: r.upperBound..<text.endIndex) == nil else {
                    throw PoopError("原文已经变了，请重新体检")
                }
                text.replaceSubrange(r, with: edit.new)
            }
            let dir = store.dir + "/fixes"
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let backup = UUID().uuidString
            try current.write(to: URL(fileURLWithPath: dir + "/" + backup))
            let data = Data(text.utf8)
            try write(data, f.path)
            absorb(f.path)
            let rec = FixRecord(id: f.id, path: f.path, title: f.title, time: Date(), backup: backup, after: sha(data))
            var list = (fm.contents(atPath: fixFile).flatMap { try? JSONDecoder().decode([FixRecord].self, from: $0) } ?? []).filter { $0.id != f.id }
            list.insert(rec, at: 0)
            try saveFixes(Array(list.prefix(200)))
            return rec
        }
    }

    /// Puts the file back as it was, unless it was edited again since.
    public func undoFix(_ id: String) throws {
        try queue.sync {
            let fm = FileManager.default
            var list = fm.contents(atPath: fixFile).flatMap { try? JSONDecoder().decode([FixRecord].self, from: $0) } ?? []
            guard let i = list.firstIndex(where: { $0.id == id }) else { throw PoopError("找不到这次修改的记录") }
            let r = list[i], box = store.dir + "/fixes/" + r.backup
            guard fm.contents(atPath: r.path).map(sha) == r.after else { throw Self.conflict }
            guard let old = fm.contents(atPath: box) else { throw PoopError("没有备份，无法还原") }
            try write(old, r.path)
            absorb(r.path)
            try? fm.removeItem(atPath: box)
            list.remove(at: i)
            try saveFixes(list)
        }
    }

    // MARK: Removing things the user chose

    public struct RemovalRecord: Codable, Identifiable, Sendable {
        public struct File: Codable, Sendable { var path: String; var backup: String; var after: String }
        public struct Moved: Codable, Sendable { var from: String; var to: String }
        public var id: UUID
        public var title: String
        public var time: Date
        public var refs: [ItemRef]
        public var mode: EditMode?   // nil in records written before there was a choice: a delete
        var files: [File]
        var moved: [Moved]
    }

    private var removalFile: String { store.dir + "/removals.json" }
    private func loadRemovals() -> [RemovalRecord] {
        FileManager.default.contents(atPath: removalFile).flatMap { try? JSONDecoder().decode([RemovalRecord].self, from: $0) } ?? []
    }
    public func removals() -> [RemovalRecord] { queue.sync { loadRemovals() } }

    /// Where each of these config item ids is currently defined, among files under the given folders.
    public func locate(_ ids: Set<String>, under prefixes: [String]) -> [ItemRef] {
        queue.sync {
            saved.baseline.flatMap { path, s in
                prefixes.contains(where: { path.hasPrefix($0) }) ? s.items.filter { ids.contains($0.id) }.map { ItemRef(path: path, item: $0.id) } : []
            }.sorted { ($0.path, $0.item ?? "") < ($1.path, $1.item ?? "") }
        }
    }

    /// Takes the items out. Every file is backed up first and folders are moved into the store, never deleted;
    /// nothing is written until every change has been worked out, and a failure part way puts back what was done.
    public func remove(_ refs: [ItemRef], title: String, mode: EditMode = .delete) throws -> RemovalRecord {
        guard !refs.isEmpty else { throw PoopError("没有选中可以\(mode.title)的项") }
        guard refs.allSatisfy({ $0.supports(mode) }) else { throw PoopError("其中有不能在这里\(mode.title)的项") }
        return try queue.sync {
            let fm = FileManager.default, id = UUID()
            let box = store.dir + "/removed/" + id.uuidString
            var plans: [(path: String, old: Data, new: Data)] = []
            for (path, list) in Dictionary(grouping: refs.filter { $0.entry == nil }, by: \.path) {
                guard let t = rules.target(for: path), let current = fm.contents(atPath: path) else { throw PoopError("\((path as NSString).abbreviatingWithTildeInPath) 已经不在了") }
                let ids = list.compactMap(\.item)
                let new: Data
                switch t.kind {
                case .json: new = try Removal.json(current, path: path, ids: ids, mode: mode)
                case .toml: new = Data(try Removal.toml(String(decoding: current, as: UTF8.self), ids: ids, mode: mode).utf8)
                default: throw PoopError("\((path as NSString).lastPathComponent) 里的内容不能在这里移除")
                }
                plans.append((path, current, new))
            }
            let entries = refs.filter { $0.entry != nil }
            for r in entries where Self.fingerprint(r.path + "/" + r.entry!) == nil { throw PoopError("\(r.entry!) 已经不在了") }

            try fm.createDirectory(atPath: box, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var rec = RemovalRecord(id: id, title: title, time: Date(), refs: refs, mode: mode, files: [], moved: [])
            do {
                for (i, p) in plans.enumerated() {
                    let backup = "file-\(i)"
                    try p.old.write(to: URL(fileURLWithPath: box + "/" + backup))
                    try write(p.new, p.path)
                    rec.files.append(.init(path: p.path, backup: backup, after: sha(p.new)))
                }
                for (i, r) in entries.enumerated() {
                    let from = r.path + "/" + r.entry!, to = box + "/entry-\(i)-" + r.entry!
                    try fm.moveItem(atPath: from, toPath: to)
                    rec.moved.append(.init(from: from, to: to))
                }
            } catch {
                try? putBack(rec)
                for p in Set(refs.map(\.path)) { absorb(p) }
                throw error
            }
            for p in Set(refs.map(\.path)) { absorb(p) }
            var list = loadRemovals()
            list.insert(rec, at: 0)
            try JSONEncoder().encode(Array(list.prefix(200))).write(to: URL(fileURLWithPath: removalFile), options: .atomic)
            publish()
            return rec
        }
    }

    /// Puts everything back, unless something was changed again since; then nothing is touched.
    public func undoRemoval(_ id: UUID) throws {
        try queue.sync {
            var list = loadRemovals()
            guard let i = list.firstIndex(where: { $0.id == id }) else { throw PoopError("找不到这次移除的记录") }
            let r = list[i], fm = FileManager.default
            for f in r.files where fm.contents(atPath: f.path).map(sha) != f.after { throw Self.conflict }
            for m in r.moved where fm.fileExists(atPath: m.from) || Self.fingerprint(m.to) == nil { throw Self.conflict }
            try putBack(r)
            for p in Set(r.refs.map(\.path)) { absorb(p) }
            try? fm.removeItem(atPath: store.dir + "/removed/" + id.uuidString)
            list.remove(at: i)
            try JSONEncoder().encode(list).write(to: URL(fileURLWithPath: removalFile), options: .atomic)
            publish()
        }
    }

    private func putBack(_ r: RemovalRecord) throws {
        let fm = FileManager.default, box = store.dir + "/removed/" + r.id.uuidString
        for f in r.files {
            guard let old = fm.contents(atPath: box + "/" + f.backup) else { throw PoopError("没有备份，无法还原") }
            try write(old, f.path)
        }
        for m in r.moved { try fm.moveItem(atPath: m.to, toPath: m.from) }
    }

    /// Our own write: take it into the baseline of whatever target covers the path.
    private func absorb(_ path: String) {
        for p in [path, realPath(path)] {
            guard let (t, _) = index.match(p) else { continue }
            if let now = read(t, old: saved.baseline[t.path] ?? .absent) { saved.baseline[t.path] = now }
            lastSeen[t.path] = Date()
            dirty[t] = nil
        }
        persist()
    }

    public func setRule(_ rule: ActorRule) {
        queue.sync { saved.rules.removeAll { $0.key == rule.key }; saved.rules.append(rule); persist(); publish() }
    }
    public func removeRule(_ key: String) { queue.sync { saved.rules.removeAll { $0.key == key }; persist(); publish() } }

    public func clearHistory() {
        queue.sync { saved.incidents.removeAll { $0.status != .pending }; store.collectGarbage(saved); persist(); publish() }
    }

    /// Undo exactly this incident. Anything edited since is left alone and reported as a conflict.
    private func undo(_ inc: Incident) throws {
        guard let t = rules.target(for: inc.path) else { throw PoopError("这个位置已不在监控范围") }
        switch t.kind {
        case .dir: try undoEntries(t, inc)
        case .json: try undoJSON(t, inc)
        case .toml: try undoToml(t, inc)
        case .text: try undoText(t, inc)
        }
        if let now = read(t, old: saved.baseline[t.path] ?? .absent) { saved.baseline[t.path] = now }
        lastSeen[t.path] = Date()
    }

    private static let conflict = PoopError("之后又被改过，为免误伤没有动它，请手动处理")

    private func undoEntries(_ t: Target, _ inc: Incident) throws {
        let fm = FileManager.default
        for c in inc.changes {
            let path = t.path + "/" + c.id
            let now = Self.fingerprint(path), before = inc.before.entries[c.id], after = inc.after.entries[c.id]
            if Entry.same(now, before) { continue }
            guard Entry.same(now, after) else { throw Self.conflict }
            if let b = before, b.kind != .link, b.backup.map({ fm.fileExists(atPath: store.backupPath($0)) }) != true {
                throw PoopError("没有 \(c.id) 的备份，无法还原")
            }
            if now != nil { try store.quarantine(path) }
            guard let b = before else { continue }
            try fm.createDirectory(atPath: t.path, withIntermediateDirectories: true)
            if b.kind == .link { try fm.createSymbolicLink(atPath: path, withDestinationPath: b.link!) }
            else { try fm.copyItem(atPath: store.backupPath(b.backup!), toPath: path) }
        }
        // Remove directories the intruder created, but only while empty (rmdir refuses otherwise).
        if !inc.before.exists, !rules.systemDirs.contains(t.path), rmdir(t.path) == 0 {
            rmdir((t.path as NSString).deletingLastPathComponent)
        }
    }

    private func undoJSON(_ t: Target, _ inc: Incident) throws {
        let current = FileManager.default.contents(atPath: t.path)
        guard let current else {
            guard let b = store.blob(inc.before.blob) else { throw PoopError("没有备份，无法还原") }
            return try write(b, t.path)
        }
        if !inc.before.exists, sha(current) == inc.after.digest { return try store.quarantine(t.path) }
        let before = store.blob(inc.before.blob).map { JSONSurgery($0) }
        let after = store.blob(inc.after.blob).map { JSONSurgery($0) }
        var doc = JSONSurgery(current)
        for kp in Set(inc.changes.map(\.keyPath)) {
            let old = before?.value(at: kp)
            let now = doc.value(at: kp)
            if now == old { continue }
            guard now == after?.value(at: kp), doc.set(old, at: kp) else { throw Self.conflict }
        }
        // Never write back something that no longer parses.
        guard ConfigParser.items(doc.data, kind: .json, path: t.path) != nil else { throw PoopError("还原结果不是合法 JSON，已放弃") }
        guard FileManager.default.contents(atPath: t.path) == current else { throw PoopError("文件正在被写入，请再试一次") }
        try write(doc.data, t.path)
    }

    private func undoToml(_ t: Target, _ inc: Incident) throws {
        guard let current = FileManager.default.contents(atPath: t.path) else {
            guard let b = store.blob(inc.before.blob) else { throw PoopError("没有备份，无法还原") }
            return try write(b, t.path)
        }
        if !inc.before.exists, sha(current) == inc.after.digest { return try store.quarantine(t.path) }
        let text = String(decoding: current, as: UTF8.self)
        let now = Dictionary(ConfigParser.tomlItems(text).map { ($0.id, $0.digest) }, uniquingKeysWith: { a, _ in a })
        for c in inc.changes where now[c.id] != inc.after.items.first(where: { $0.id == c.id })?.digest { throw Self.conflict }
        let before = store.blob(inc.before.blob).map { String(decoding: $0, as: UTF8.self) } ?? ""
        try write(Data(ConfigParser.restoreToml(current: text, before: before, ids: Set(inc.changes.map(\.id))).utf8), t.path)
    }

    private func undoText(_ t: Target, _ inc: Incident) throws {
        let current = FileManager.default.contents(atPath: t.path)
        if current.map(sha) == inc.after.digest {
            guard inc.before.exists else { return try store.quarantine(t.path) }
            guard let b = store.blob(inc.before.blob) else { throw PoopError("没有备份，无法还原") }
            return try write(b, t.path)
        }
        // Edited since. If the intruder only added lines and each block is still there once, cut just those.
        let (plus, minus) = Self.lineDiff(text(inc.before), text(inc.after))
        guard let current, minus.isEmpty, !plus.isEmpty, inc.before.exists else { throw Self.conflict }
        var blocks: [[String]] = [], last = -2
        for (o, line) in plus {
            if o == last + 1 { blocks[blocks.count - 1].append(line) } else { blocks.append([line]) }
            last = o
        }
        var lines = String(decoding: current, as: UTF8.self).components(separatedBy: "\n")
        for b in blocks {
            let hits = lines.count < b.count ? [] : (0...(lines.count - b.count)).filter { Array(lines[$0..<($0 + b.count)]) == b }
            guard hits.count == 1 else { throw Self.conflict }
            lines.removeSubrange(hits[0]..<(hits[0] + b.count))
        }
        try write(Data(lines.joined(separator: "\n").utf8), t.path)
    }

    /// Atomic, keeps permissions, and writes through symlinks instead of replacing them.
    private func write(_ d: Data, _ path: String) throws {
        let real = realPath(path), fm = FileManager.default
        let mode = (try? fm.attributesOfItem(atPath: real))?[.posixPermissions] ?? 0o600
        try fm.createDirectory(atPath: (real as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try d.write(to: URL(fileURLWithPath: real), options: .atomic)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: real)
    }

    // MARK: Locks (the immutable flag: even root tools fail until it is cleared)

    public func lockable() -> [(path: String, locked: Bool)] {
        queue.sync {
            index.targets.filter { $0.kind == .text }.map { t in
                var st = stat()
                return (t.path, stat(t.path, &st) == 0 && st.st_flags & UInt32(UF_IMMUTABLE) != 0)
            }
        }
    }

    public func setLock(_ path: String, _ on: Bool) throws {
        var st = stat()
        guard stat(path, &st) == 0 else { throw PoopError("文件不存在") }
        let flags = on ? st.st_flags | UInt32(UF_IMMUTABLE) : st.st_flags & ~UInt32(UF_IMMUTABLE)
        guard chflags(path, flags) == 0 else { throw PoopError(String(cString: strerror(errno))) }
    }

    // MARK: Inventory

    public func inventory() -> [InventoryGroup] {
        queue.sync {
            var groups: [String: InventoryGroup] = [:]
            func add(_ c: Category, _ summary: String, _ source: String?, _ path: String, missing: String? = nil, ref: ItemRef? = nil, off: Bool? = nil) {
                let key = c.rawValue + summary
                groups[key, default: InventoryGroup(category: c, summary: summary, source: source, paths: [])].paths.append(path)
                if let off { groups[key]!.offs.append(off) }
                if let ref { groups[key]!.refs.append(ref) }
                if let missing { groups[key]!.dead[path] = missing }
            }
            for (path, s) in saved.baseline {
                guard let t = rules.target(for: path) else { continue }
                for i in s.items {
                    add(i.category, i.summary, Culprit.clue(i.evidence), path, missing: Liveness.missing(i, home: rules.home), ref: ItemRef(path: path, item: i.id), off: i.off)
                }
                for (name, e) in s.entries {
                    let p = path + "/" + name
                    add(t.category, name, e.link.flatMap(Culprit.appName), path, missing: isSymlink(p) && Liveness.gone(p) ? e.link : nil,
                        ref: ItemRef(path: path, entry: name))
                }
                if t.kind == .text, s.exists, t.category == .prompt, text(s).contains(where: { !$0.isEmpty }) {
                    add(.prompt, (path as NSString).lastPathComponent, nil, path)
                }
            }
            // One plugin, one row: the plugin manager's "installed" record folds into the switch that turns it on.
            for (key, g) in groups where g.category == .plugin && g.summary.hasPrefix("已安装插件 ") {
                let into = Category.plugin.rawValue + "插件 " + g.summary.dropFirst("已安装插件 ".count)
                guard groups[into] != nil else { continue }
                groups[into]!.paths += g.paths
                groups[into]!.refs += g.refs
                groups[into]!.dead.merge(g.dead) { a, _ in a }
                groups[key] = nil
            }
            return groups.values.map { g in var g = g; g.paths.sort(); return g }
                .sorted { ($0.category.rawValue, -$0.paths.count, $0.summary) < ($1.category.rawValue, -$1.paths.count, $1.summary) }
        }
    }
}
