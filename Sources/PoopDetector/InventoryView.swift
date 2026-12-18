import PoopCore
import SwiftUI

struct InventoryView: View {
    @EnvironmentObject var model: AppModel
    @State private var query = ""
    @State private var filter: PoopCore.Category?
    @State private var selection: Set<String> = []
    @State private var deadOnly = false
    @State private var open: Set<String>
    @State private var inspecting = false
    init(open: Set<String> = []) { _open = State(initialValue: open) }
    #if DEBUG
    /// Screenshots: arrive with every dead item chosen.
    nonisolated(unsafe) static var selectDead = false
    /// Screenshots: arrive with the first switched-off item chosen and its owner open.
    nonisolated(unsafe) static var selectOff = false
    #endif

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
            return g.summary.replacingOccurrences(of: "已安装", with: "")
        }
        /// A type mark on each child only helps when the children are of more than one type.
        var mixed: Bool { Set(items.map(\.category)).count > 1 }
    }

    private func owner(_ g: InventoryGroup) -> String? {
        if let s = g.source { return s }
        guard g.category == .plugin else { return nil }
        return g.summary.contains("@") ? g.summary.components(separatedBy: "@").last?.replacingOccurrences(of: "（停用）", with: "")
            : g.summary.components(separatedBy: " ").last
    }

    static let unknown = "来源未知"

    private var owners: [Owner] {
        let hits = model.inventory.filter { g in
            (filter == nil || g.category == filter) && (!deadOnly || !g.dead.isEmpty)
                && (query.isEmpty || (g.summary + (owner(g) ?? "") + g.paths.joined()).localizedCaseInsensitiveContains(query))
        }
        return Dictionary(grouping: hits) { owner($0) ?? Self.unknown }
            .map { Owner(name: $0.key, known: $0.value.first.flatMap(owner) != nil, items: $0.value) }
            .sorted { ($0.known ? 0 : 1, -$0.items.count, $0.name) < ($1.known ? 0 : 1, -$1.items.count, $1.name) }
    }

    var body: some View {
        let list = owners
        let chosen = list.flatMap(\.items).filter { selection.contains($0.id) }
        let current = chosen.count == 1 ? chosen.first : nil
        // Icons only where they tell owners apart; if any has one, the rest keep the column so names line up.
        let icons = list.contains { ActorIcon.shows($0.name) }
        return Group {
            if list.isEmpty {
                if model.inventory.isEmpty { ContentUnavailableView("没有发现任何配置", systemImage: "list.bullet.indent") }
                else {
                    ContentUnavailableView { Label("没有匹配的内容", systemImage: "magnifyingglass") } actions: { Button("清除筛选") { query = ""; filter = nil; deadOnly = false } }
                }
            } else {
                List(selection: $selection) {
                    ForEach(list) { o in
                        DisclosureGroup(isExpanded: Binding(
                            get: { open.contains(o.id) },
                            set: { if $0 { open.insert(o.id) } else { open.remove(o.id) } })) {
                            // One group reads as one block: no lines inside it, one line where it ends.
                            ForEach(o.items) { i in
                                InventoryRow(group: i, mark: o.mixed, selected: selection.contains(i.id)) { model.requestRemoval(groups: [i], mode: $0) }
                                    .tag(i.id).listRowSeparator(i.id == o.items.last?.id ? .visible : .hidden)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if icons { ActorIcon(name: o.name, size: 20) }
                                Text(o.name).fontWeight(.medium).foregroundStyle(o.known ? .primary : .secondary)
                                Spacer()
                                if o.items.contains(where: { !$0.dead.isEmpty }) { DeadMark(text: "\(o.items.filter { !$0.dead.isEmpty }.count) 个失效") }
                                Text(o.summary).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3).contentShape(Rectangle())
                            .listRowSeparator(open.contains(o.id) ? .hidden : .visible)
                            .onTapGesture { if open.remove(o.id) == nil { open.insert(o.id) } }
                            .contextMenu {
                                let removable = o.items.filter(\.removable)
                                if !removable.isEmpty { Button("删除这组 \(removable.count) 项…") { model.requestRemoval(groups: removable) } }
                            }
                        }
                    }
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    let gs = list.flatMap(\.items).filter { ids.contains($0.id) }
                    let switches = gs.filter(\.switchable)
                    if switches.contains(where: { !$0.off }) { Button("停用") { model.requestRemoval(groups: switches.filter { !$0.off }, mode: .disable) } }
                    if switches.contains(where: \.off) { Button("启用") { model.requestRemoval(groups: switches.filter(\.off), mode: .enable) } }
                    if gs.contains(where: \.removable) { Button(gs.count == 1 ? "删除…" : "删除这 \(gs.count) 项…") { model.requestRemoval(groups: gs) } }
                    if gs.count == 1, let p = gs[0].paths.first { Button("打开目录") { reveal(p) } }
                }
                .onDeleteCommand { if !chosen.isEmpty { model.requestRemoval(groups: chosen) } }
            }
        }
        .frame(minWidth: 420)
        .withRemovals()
        // Searching opens the matches once; they can still be folded by hand.
        .onChange(of: query) { if !query.isEmpty { open.formUnion(owners.map(\.id)) } }
        .onChange(of: selection) { if !chosen.isEmpty { inspecting = true } }
        .onAppear {
            #if DEBUG
            if Self.selectOff, let o = owners.first(where: { $0.items.contains { $0.switchable && $0.off } }) {
                open.insert(o.id)
                selection = [o.items.first { $0.switchable && $0.off }!.id]
            }
            #endif
            guard model.preset == .dead else { return }
            model.preset = nil
            deadOnly = true
            // Open only the owners that hold something dead.
            open.formUnion(owners.filter { $0.items.contains { !$0.dead.isEmpty } }.map(\.id))
            #if DEBUG
            if Self.selectDead { selection = Set(model.inventory.filter { !$0.dead.isEmpty }.map(\.id)) }
            #endif
        }
        .navigationTitle("文件清单")
        .searchable(text: $query, prompt: "名称、来源或路径")
        .toolbar {
            Picker("类别", selection: $filter) {
                Text("所有类别").tag(PoopCore.Category?.none)
                ForEach(PoopCore.Category.allCases, id: \.self) { c in Text(c.title).tag(Optional(c)) }
            }
            // Only offered when there is something to find.
            let dead = model.inventory.filter { !$0.dead.isEmpty }.count
            if dead > 0 || deadOnly {
                Toggle(isOn: $deadOnly) { Text("只看失效 \(dead)") }.help("链接断了，或者要运行的程序已经不在")
            }
            Button { model.requestRemoval(groups: chosen) } label: { Label("删除", systemImage: "trash") }
                .disabled(!chosen.contains(where: \.removable)).help("删除选中的项（⌫）")
            Button { inspecting.toggle() } label: { Label("详情", systemImage: "sidebar.trailing") }
        }
        .inspector(isPresented: $inspecting) {
            Group {
                if chosen.count > 1 { several(chosen) } else { inspector(current) }
            }
            .inspectorColumnWidth(min: 240, ideal: 290, max: 420)
        }
    }

    /// Several rows chosen: what they are, and one button for all of them.
    private func several(_ gs: [InventoryGroup]) -> some View {
        let ok = gs.filter(\.removable)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("已选 \(gs.count) 项").font(.title3.bold())
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(gs.prefix(12)) { g in Text(g.summary.components(separatedBy: " → ")[0]).lineLimit(1) }
                    if gs.count > 12 { Text("另有 \(gs.count - 12) 项").foregroundStyle(.secondary) }
                }
                let on = gs.filter { $0.switchable && !$0.off }, off = gs.filter { $0.switchable && $0.off }
                if !on.isEmpty || !off.isEmpty || !ok.isEmpty {
                    HStack {
                        if !on.isEmpty { Button("停用 \(on.count) 项") { model.requestRemoval(groups: on, mode: .disable) } }
                        if !off.isEmpty { Button("启用 \(off.count) 项") { model.requestRemoval(groups: off, mode: .enable) } }
                        if !ok.isEmpty { Button("删除 \(ok.count) 项…", role: .destructive) { model.requestRemoval(groups: gs) } }
                    }
                    Text("改之前会先备份，随时可以撤销。").font(.caption).foregroundStyle(.secondary)
                }
                if ok.count < gs.count { Text("其中 \(gs.count - ok.count) 项不能在这里删除。").font(.callout).foregroundStyle(.secondary) }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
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
                        if g.switchable { SwitchState(off: g.off).padding(.top, 4) }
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
                            Button { reveal(p) } label: { Text(short(p)).lineLimit(1).truncationMode(.middle) }
                                .buttonStyle(.link).font(.callout.monospaced()).help(p)
                        }
                    }
                    removal(g)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("选一项查看命令和位置").foregroundStyle(.secondary).multilineTextAlignment(.center).padding(32)
            }
        }
    }
}

extension InventoryView {
    /// The way out for one item, with what it will do; or, when it cannot be done here, where to do it.
    @ViewBuilder func removal(_ g: InventoryGroup) -> some View {
        if g.removable || g.switchable {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if g.switchable {
                        Button(g.off ? "启用" : "停用") { model.requestRemoval(groups: [g], mode: g.off ? .enable : .disable) }
                    }
                    if g.removable { Button("删除…", role: .destructive) { model.requestRemoval(groups: [g]) } }
                }
                VStack(alignment: .leading, spacing: 2) {
                    if g.switchable {
                        Text(g.off ? "启用：Agent 下次启动时重新加载它。" : "停用：Agent 不再加载它，配置还留着，随时能启用。")
                    }
                    if g.removable {
                        Text(g.category == .plugin && g.refs.contains { $0.item?.hasPrefix("plugin:") == true || $0.item?.hasPrefix("installed:") == true }
                             ? "删除：从配置和插件列表里去掉，插件文件移到存放区。"
                             : g.refs.contains { $0.entry != nil } ? "删除：移到拉屎检测器的存放区。" : "删除：从配置里去掉这一项。")
                    }
                    Text("改之前都会先备份，随时可以撤销。")
                }
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else if g.category == .prompt || g.category == .shell {
            Text("这是你自己写的文件，请打开后手动修改。").font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// On or off, said in words with a symbol, never by colour alone.
struct SwitchState: View {
    let off: Bool
    var body: some View {
        Label(off ? "已停用" : "已启用", systemImage: off ? "pause.circle" : "checkmark.circle")
            .font(.callout.weight(.medium))
            .foregroundStyle(off ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.green))
    }
}

/// One item. The remove button shows on hover or selection, so a row can be cleaned in one click
/// without a column of buttons competing with the names.
struct InventoryRow: View {
    let group: InventoryGroup
    let mark: Bool
    let selected: Bool
    let act: (EditMode) -> Void
    @State private var hover = false

    var body: some View {
        let parts = group.summary.components(separatedBy: " → ")
        let off = group.switchable && group.off
        HStack(spacing: 8) {
            if mark { Image(systemName: group.category.symbol).foregroundStyle(.secondary).frame(width: 16).help(group.category.title) }
            Text(parts[0]).lineLimit(1).truncationMode(.middle).foregroundStyle(off ? .secondary : .primary)
                .frame(width: parts.count > 1 ? 190 : nil, alignment: .leading).help(parts[0])
            if parts.count > 1 {
                Text(parts[1].replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.callout.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            // Switched off is a state, so it stays visible, not only on hover.
            if off { Text("已停用").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1).overlay(Capsule().strokeBorder(.tertiary)) }
            Spacer()
            if !group.dead.isEmpty { DeadMark(text: group.dead.count == group.paths.count ? "失效" : "\(group.dead.count) 处失效") }
            if (group.removable || group.switchable), hover || selected {
                HStack(spacing: 6) {
                    if group.switchable { Button(off ? "启用" : "停用") { act(off ? .enable : .disable) } }
                    if group.removable { Button("删除") { act(.delete) } }
                }
                .buttonStyle(.bordered).controlSize(.small)
            } else {
                Text(group.paths.count == 1 ? Place.name(group.paths[0]) : "\(group.paths.count) 处").foregroundStyle(.secondary)
            }
        }
        .onHover { hover = $0 }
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
