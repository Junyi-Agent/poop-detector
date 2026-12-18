import PoopCore
import SwiftUI

struct InventoryView: View {
    @EnvironmentObject var model: AppModel
    @State private var query = ""
    @State private var filter: PoopCore.Category?
    @State private var selected: String?
    @State private var deadOnly = false
    @State private var open: Set<String>
    @State private var inspecting = false
    init(open: Set<String> = []) { _open = State(initialValue: open) }

    struct Owner: Identifiable {
        var name: String; var known: Bool; var items: [InventoryGroup]
        var id: String { name }
        var summary: String {
            // One plugin leaves separate "registered", "installed" and "enabled" records; count it once.
            let counts = Dictionary(grouping: items, by: \.category).mapValues { Set($0.map(Self.thing)).subtracting([""]).count }
            return PoopCore.Category.allCases.compactMap { c in counts[c].flatMap { $0 > 0 ? c.counted($0) : nil } }.joined(separator: "、")
        }
        private static func thing(_ g: InventoryGroup) -> String {
            guard g.category == .plugin else { return g.id }
            if g.summary.hasPrefix("插件市场") { return "" }
            return g.summary.replacingOccurrences(of: "已安装", with: "").replacingOccurrences(of: "（停用）", with: "")
        }
        /// Shown when the owner has no app icon of its own.
        var symbol: String {
            Dictionary(grouping: items, by: \.category).max { ($0.value.count, $1.key.rawValue) < ($1.value.count, $0.key.rawValue) }?.key.symbol ?? "app"
        }
    }

    private func owner(_ g: InventoryGroup) -> String? {
        if let s = g.source { return s }
        guard g.category == .plugin else { return nil }
        return g.summary.contains("@") ? g.summary.components(separatedBy: "@").last?.replacingOccurrences(of: "（停用）", with: "")
            : g.summary.components(separatedBy: " ").last
    }

    private var owners: [Owner] {
        let hits = model.inventory.filter { g in
            (filter == nil || g.category == filter) && (!deadOnly || !g.dead.isEmpty)
                && (query.isEmpty || (g.summary + (owner(g) ?? "") + g.paths.joined()).localizedCaseInsensitiveContains(query))
        }
        return Dictionary(grouping: hits) { owner($0) ?? "没有来源线索的\($0.category.noun)" }
            .map { Owner(name: $0.key, known: $0.value.first.flatMap(owner) != nil, items: $0.value) }
            .sorted { ($0.known ? 0 : 1, -$0.items.count, $0.name) < ($1.known ? 0 : 1, -$1.items.count, $1.name) }
    }

    var body: some View {
        let list = owners
        let current = list.flatMap(\.items).first { $0.id == selected }
        return Group {
            if list.isEmpty {
                if model.inventory.isEmpty { ContentUnavailableView("没有发现任何配置", systemImage: "list.bullet.indent") }
                else {
                    ContentUnavailableView { Label("没有匹配的内容", systemImage: "magnifyingglass") } actions: { Button("清除筛选") { query = ""; filter = nil; deadOnly = false } }
                }
            } else {
                List(selection: $selected) {
                    ForEach(list) { o in
                        DisclosureGroup(isExpanded: Binding(
                            get: { open.contains(o.id) },
                            set: { if $0 { open.insert(o.id) } else { open.remove(o.id) } })) {
                            ForEach(o.items) { item($0).tag($0.id) }
                        } label: {
                            HStack(spacing: 10) {
                                ActorIcon(name: o.name, size: 24, symbol: o.symbol)
                                Text(o.name).fontWeight(.medium)
                                Spacer()
                                if o.items.contains(where: { !$0.dead.isEmpty }) { DeadMark(text: "\(o.items.filter { !$0.dead.isEmpty }.count) 个失效") }
                                Text(o.summary).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3).contentShape(Rectangle())
                            .onTapGesture { if open.remove(o.id) == nil { open.insert(o.id) } }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 420)
        // Searching opens the matches once; they can still be folded by hand.
        .onChange(of: query) { if !query.isEmpty { open.formUnion(owners.map(\.id)) } }
        .onChange(of: selected) { if current != nil { inspecting = true } }
        .navigationTitle("文件清单")
        .searchable(text: $query, prompt: "名称、来源或路径")
        .toolbar {
            Picker("类别", selection: $filter) {
                Text("所有类别").tag(PoopCore.Category?.none)
                ForEach(PoopCore.Category.allCases, id: \.self) { c in Text(c.title).tag(Optional(c)) }
            }
            Toggle(isOn: $deadOnly) { Text("只看失效") }.help("链接断了，或者要运行的程序已经不在")
            Button { inspecting.toggle() } label: { Label("详情", systemImage: "sidebar.trailing") }
        }
        .inspector(isPresented: $inspecting) { inspector(current).inspectorColumnWidth(min: 240, ideal: 290, max: 420) }
    }

    private func item(_ g: InventoryGroup) -> some View {
        let parts = g.summary.components(separatedBy: " → ")
        return HStack(spacing: 8) {
            Image(systemName: g.category.symbol).foregroundStyle(.secondary).frame(width: 18).help(g.category.title)
            Text(parts[0]).lineLimit(1).truncationMode(.middle).frame(width: parts.count > 1 ? 190 : nil, alignment: .leading).help(parts[0])
            if parts.count > 1 {
                Text(parts[1].replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.callout.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if !g.dead.isEmpty { DeadMark(text: g.dead.count == g.paths.count ? "失效" : "\(g.dead.count) 处失效") }
            // Copies in many places are the one anomaly worth a mark.
            if g.paths.count > 5 {
                Label("\(g.paths.count) 处", systemImage: "square.on.square").labelStyle(.titleAndIcon).foregroundStyle(Color.waste)
            } else { Text(g.paths.count == 1 ? Place.name(g.paths[0]) : "\(g.paths.count) 处").foregroundStyle(.secondary) }
        }
    }

    private func inspector(_ g: InventoryGroup?) -> some View {
        ScrollView {
            if let g {
                let parts = g.summary.components(separatedBy: " → ")
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(parts[0]).font(.title3.bold()).textSelection(.enabled)
                        Text(g.category.title + (owner(g).map { "，来自 \($0)（按内容推测）" } ?? "")).foregroundStyle(.secondary)
                    }
                    if parts.count > 1 {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("命令").fontWeight(.semibold)
                            Text(parts.dropFirst().joined(separator: " → ")).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                    if !g.dead.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            DeadMark(text: "已失效").fontWeight(.semibold)
                            Text("找不到它指向的文件，装它的 app 可能已经卸载：").fixedSize(horizontal: false, vertical: true)
                            ForEach(Set(g.dead.values).sorted().prefix(5), id: \.self) { Text(short($0)).font(.callout.monospaced()).textSelection(.enabled) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("在 \(g.paths.count) 处").fontWeight(.semibold)
                        ForEach(g.paths, id: \.self) { p in
                            Button(short(p)) { reveal(p) }.buttonStyle(.link).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help(p)
                        }
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("选一项查看命令和位置").foregroundStyle(.secondary).multilineTextAlignment(.center).padding(32)
            }
        }
    }
}

struct DeadMark: View {
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, Color.waste)
            Text(text)
        }
    }
}
