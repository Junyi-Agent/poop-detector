import PoopCore
import SwiftUI

/// What the user asked to change, waiting for confirmation (deletes) or done at once (switches).
struct RemovalRequest: Identifiable {
    let id = UUID()
    var names: [String]
    var refs: [ItemRef]
    var mode: EditMode = .delete
    /// Context rows this stands for, so they leave the table at once and come back on undo.
    var units: [String] = []
    /// Things that cannot be done in place, with why; shown so nothing is silently skipped.
    var skipped: [String] = []

    var verb: String { mode.title }
    var title: String { names.count == 1 ? "\(verb) \(names[0])" : "\(verb) \(names.count) 项" }
}

extension AppModel {
    /// Where a context row lives in the agent's own files. Empty when it cannot be found there.
    func refs(for u: ContextUnit) -> [ItemRef] {
        guard let engine else { return [] }
        let roots = u.agent == .claude ? [home + "/.claude/", home + "/.claude.json"] : [home + "/.codex/"]
        switch u.kind {
        case .plugin: return engine.locate(["plugin:" + u.name], under: roots)
        case .mcp: return engine.locate(["mcp::" + u.name, "mcp:" + u.name], under: roots)
        case .skill:
            guard let p = u.path else { return [] }
            return [ItemRef(path: (p as NSString).deletingLastPathComponent, entry: (p as NSString).lastPathComponent)]
        default: return []
        }
    }

    /// Whether this row has an on/off switch, judged by kind so drawing a row never touches the engine.
    func switchable(_ u: ContextUnit) -> Bool { u.kind == .plugin || (u.kind == .mcp && u.agent == .codex) }

    /// Deleting a plugin means all of it: the switch, the plugin manager's record and its downloaded files.
    /// Leaving any one behind makes the agent complain about a plugin it can no longer find.
    private func wholePlugin(_ refs: [ItemRef]) -> [ItemRef] {
        guard let engine else { return refs }
        var out = refs
        for r in refs {
            guard let id = r.item, id.hasPrefix("plugin:") || id.hasPrefix("installed:") else { continue }
            let name = String(id.drop { $0 != ":" }.dropFirst())
            let codex = r.path.contains("/.codex/")
            let root = codex ? home + "/.codex/" : home + "/.claude/"
            out += engine.locate(["plugin:" + name, "installed:" + name], under: codex ? [root] : [root, home + "/.claude.json"])
            let bits = name.components(separatedBy: "@")
            if bits.count == 2 {
                let dir = root + "plugins/cache/" + bits[1]
                if FileManager.default.fileExists(atPath: dir + "/" + bits[0]) { out.append(ItemRef(path: dir, entry: bits[0])) }
            }
        }
        var seen = Set<ItemRef>()
        return out.filter { seen.insert($0).inserted }
    }

    func requestRemoval(units list: [ContextUnit], mode: EditMode = .delete) {
        var req = RemovalRequest(names: [], refs: [], mode: mode)
        for u in list {
            let r = refs(for: u)
            if r.isEmpty || !r.allSatisfy({ $0.supports(mode) }) {
                req.skipped.append(u.kind == .host || u.kind == .prompt ? "\(u.name)：这是 Agent 自带的或你写的说明文件"
                                   : mode != .delete ? "\(u.name)：没有开关，只能删除"
                                   : "\(u.name)：没在配置文件里找到，可以复制卸载命令自己运行")
                continue
            }
            req.names.append(u.kind == .plugin ? u.name.components(separatedBy: "@")[0] : u.name)
            req.refs += r
            req.units.append(u.id)
        }
        submit(req)
    }

    func requestRemoval(groups list: [InventoryGroup], mode: EditMode = .delete) {
        var req = RemovalRequest(names: [], refs: [], mode: mode)
        for g in list {
            let name = g.summary.components(separatedBy: " → ")[0]
            guard mode == .delete ? g.removable : g.switchable else {
                req.skipped.append("\(name)：" + (g.category == .prompt || g.category == .shell ? "这是你自己写的文件，请打开后手动修改"
                                                  : mode != .delete ? "没有开关，只能删除" : "这一项不能在这里删除"))
                continue
            }
            // Already in the asked state: nothing to do, and saying so beats a change that changes nothing.
            if mode == .disable, g.off { req.skipped.append("\(name)：已经停用了"); continue }
            if mode == .enable, !g.off { req.skipped.append("\(name)：已经是启用的"); continue }
            req.names.append(name)
            req.refs += mode == .delete ? g.refs : g.refs.filter { $0.supports(mode) }
        }
        submit(req)
    }

    /// Switches are flipped at once, with undo on screen; deleting asks first.
    private func submit(_ req: RemovalRequest) {
        var req = req
        if req.mode == .delete { req.refs = wholePlugin(req.refs) }
        if req.mode == .delete || req.refs.isEmpty { removing = req } else { perform(req) }
    }

    func perform(_ req: RemovalRequest) {
        guard let engine, !req.refs.isEmpty else { return }
        do {
            let rec = try engine.remove(req.refs, title: req.title, mode: req.mode)
            removedUnits[rec.id] = req.units
            withAnimation(AppModel.motion) {
                lastRemoval = rec
                setDisabled(req.units, req.mode != .enable)
            }
        } catch { self.error = "没能\(req.verb)：\(error.localizedDescription)" }
        reload()
    }

    func undoRemoval(_ rec: Engine.RemovalRecord) {
        guard let engine else { return }
        do {
            try engine.undoRemoval(rec.id)
            withAnimation(AppModel.motion) {
                setDisabled(removedUnits[rec.id] ?? [], rec.mode == .enable)
                if lastRemoval?.id == rec.id { lastRemoval = nil }
            }
            removedUnits[rec.id] = nil
        } catch { self.error = "没能撤销：\(error.localizedDescription)" }
        reload()
    }

    /// Taken out of the agent's config means it no longer loads: the same as switched off for the budget.
    private func setDisabled(_ ids: [String], _ off: Bool) {
        guard var r = report, !ids.isEmpty else { return }
        for i in r.units.indices where ids.contains(r.units[i].id) { r.units[i].disabled = off }
        report = r
    }
}

/// The one confirmation every removal goes through: what, where, and that it can be undone.
struct RemovalDialog: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content.confirmationDialog(model.removing.map { $0.refs.isEmpty ? "这些不能在这里\($0.verb)" : $0.title + "？" } ?? "",
                                   isPresented: Binding(get: { model.removing != nil }, set: { if !$0 { model.removing = nil } }),
                                   presenting: model.removing) { req in
            if !req.refs.isEmpty { Button(req.verb, role: .destructive) { model.perform(req) } }
        } message: { req in
            Text(message(req))
        }
    }

    private func message(_ req: RemovalRequest) -> String {
        var lines: [String] = []
        if req.names.count > 1 { lines.append(req.names.prefix(8).joined(separator: "、") + (req.names.count > 8 ? " 等 \(req.names.count) 项" : "")) }
        let files = Set(req.refs.filter { $0.entry == nil }.map { short($0.path) }).sorted()
        if !files.isEmpty { lines.append("会改动：" + files.joined(separator: "、")) }
        if req.refs.contains(where: { $0.item?.hasPrefix("installed:") == true || $0.item?.hasPrefix("plugin:") == true }) {
            lines.append("插件会整个删掉：配置里的开关、插件列表里的记录，以及下载下来的插件文件。")
        }
        if req.refs.contains(where: { $0.entry != nil }) { lines.append("文件夹会先移到拉屎检测器的存放区，不会直接抹掉。") }
        if !req.refs.isEmpty { lines.append("改之前会先备份，随时可以撤销。") }
        if !req.skipped.isEmpty { lines.append("跳过：\n" + req.skipped.prefix(6).joined(separator: "\n")) }
        return lines.joined(separator: "\n\n")
    }
}

/// After a removal, the way back stays on screen until the next one.
struct RemovalBar: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let r = model.lastRemoval {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").foregroundStyle(.secondary)
                Text("已\(r.title)").lineLimit(1)
                Spacer()
                Button("撤销") { model.undoRemoval(r) }
                Button { withAnimation(AppModel.motion) { model.lastRemoval = nil } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("关闭")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
            .padding(12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

extension View {
    /// Confirmation for removals, and the undo bar after one.
    func withRemovals() -> some View {
        modifier(RemovalDialog()).safeAreaInset(edge: .bottom, spacing: 0) { RemovalBar() }
    }
}
