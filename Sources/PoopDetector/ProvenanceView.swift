import PoopCore
import SwiftUI

extension AppModel {
    /// Where a skill lives and who put it there, from the disk alone. Cached: rows ask for it while drawing.
    func provenance(_ path: String) -> Provenance {
        if let p = provenances[path] { return p }
        let p = ProvenanceFinder.quick(path, home: home)
        provenances[path] = p
        return p
    }

    /// The change this app itself recorded when the folder appeared, with the writer it saw.
    func noticed(_ path: String) -> Incident? {
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        return snap.incidents.last { i in
            i.path == dir && !i.culprits.isEmpty
                && i.changes.contains { $0.verb == .added && ($0.keyPath.last == name || $0.id.hasSuffix(name) || $0.summary.contains(name)) }
        }
    }

    /// Who installed it, in a few words for a table row; nil when nothing on disk says.
    func installer(_ path: String) -> String? {
        if let i = noticed(path) { return i.who }
        if let i = provenance(path).installer { return i }
        if let c = creators[path], let c { return c.agent.title }
        return nil
    }
}

/// 来源: where a context row really lives and, for skills, who put it there.
struct OriginSection: View {
    @EnvironmentObject var model: AppModel
    let unit: ContextUnit
    @State private var searching = false
    @State private var found: CreatedBy??

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("来源").fontWeight(.semibold)
            if unit.kind == .skill, let path = unit.path { skill(path) } else { config() }
        }
    }

    @ViewBuilder private func skill(_ path: String) -> some View {
        let p = model.provenance(path)
        let seen = model.noticed(path)
        fact("装在哪") {
            pathLine(p.location)
            if let t = p.target { Text("这是一个链接，文件实际在 \(short(t))").foregroundStyle(.secondary) }
            if !p.alsoAt.isEmpty { Text("同一份文件也出现在 " + p.alsoAt.map { short(($0 as NSString).deletingLastPathComponent) }.joined(separator: "、")).foregroundStyle(.secondary) }
        }
        if let b = seen?.time ?? p.born { fact("什么时候") { Text(b.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "zh_CN")))) } }
        fact("谁装的") {
            if let i = seen {
                Text("拉屎检测器当时看到是 \(i.who) 写进来的。")
            } else if let i = p.installer {
                Text(i).fontWeight(.medium)
                if let h = p.how { Text(h).foregroundStyle(.secondary) }
            } else {
                creator(path, p)
            }
            if let u = p.uninstall {
                HStack(spacing: 4) {
                    Text("它自己的卸载方式：").foregroundStyle(.secondary)
                    Button(u) { model.copy(u) }.buttonStyle(.link).help("拷贝这条命令")
                }
            }
        }
    }

    /// Nothing on disk names the installer: look for the session that wrote the folder, once, off the main thread.
    @ViewBuilder private func creator(_ path: String, _ p: Provenance) -> some View {
        let known = found ?? model.creators[path]
        if let c = known ?? nil {
            Text("\(c.agent.title) 的一次会话").fontWeight(.medium)
            Text("会话从 \(c.date.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN")))) 开始" + (c.cwd.map { "，工作目录 \(short($0))" } ?? "") + "。它运行了：")
                .foregroundStyle(.secondary)
            Text(c.command).font(.caption.monospaced()).textSelection(.enabled).lineLimit(4)
                .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
            Button("打开会话记录") { reveal(c.file) }.buttonStyle(.link)
        } else if known != nil {
            Text("不知道").fontWeight(.medium)
            Text("文件夹里没写，会话记录里也没找到创建它的那一步。" + (p.hint.map { " " + $0 } ?? "")).foregroundStyle(.secondary)
        } else if searching {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在翻会话记录…").foregroundStyle(.secondary) }
        } else {
            Text("文件夹里没写是谁装的。").foregroundStyle(.secondary)
            Button("从会话记录里找") { search(path, p) }.buttonStyle(.link)
                .help("看看它出现的那一刻，哪个 Claude Code 或 Codex 会话在写这个文件夹。只在本机读，不花 token")
        }
    }

    private func search(_ path: String, _ p: Provenance) {
        guard let born = p.born else { found = .some(nil); model.creators[path] = .some(nil); return }
        searching = true
        let home = model.home
        Task.detached(priority: .userInitiated) {
            let c = ProvenanceFinder.createdBy(path, born: born, home: home)
            await MainActor.run {
                model.creators[path] = .some(c)
                found = .some(c)
                searching = false
            }
        }
    }

    /// MCP servers and plugins: the config entries that switch them on.
    @ViewBuilder private func config() -> some View {
        let refs = model.refs(for: unit)
        fact(unit.kind == .plugin ? "在哪里启用" : "写在哪") {
            if refs.isEmpty {
                Text(unit.kind == .host || unit.kind == .prompt ? "Agent 自带，或你自己写的说明文件。" : "没在配置文件里找到。").foregroundStyle(.secondary)
                if let p = unit.path { pathLine(p) }
            } else {
                ForEach(Array(Set(refs.map(\.path))).sorted(), id: \.self) { pathLine($0) }
            }
        }
        if let m = unit.kind == .plugin ? unit.name.components(separatedBy: "@").dropFirst().first : nil {
            fact("谁装的") { Text("从插件市场 \(m) 装的").fontWeight(.medium) }
        }
    }

    private func fact<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            content().fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pathLine(_ p: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(short(p)).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
            Button("打开目录") { reveal(p) }.buttonStyle(.link).font(.caption).help("在访达里打开它所在的文件夹，并选中它")
        }
    }
}
