import PoopCore
import SwiftUI

struct MainView: View {
    enum Page: String, CaseIterable, Identifiable {
        case checkup = "体检", feed = "动态", context = "上下文", inventory = "文件清单"
        var id: String { rawValue }
        var icon: String {
            switch self { case .checkup: "stethoscope"; case .feed: "tray"; case .context: "chart.bar.xaxis"; case .inventory: "list.bullet.indent" }
        }
    }
    @EnvironmentObject var model: AppModel
    @State private var page: Page?
    @State private var jumped = 0
    private let expanded: Set<String>
    /// `expanded` opens inventory owners up front.
    init(page: Page = .checkup, expanded: Set<String> = []) { _page = State(initialValue: page); self.expanded = expanded }

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { p in
                Label(p.rawValue, systemImage: p.icon).badge(p == .feed ? model.pendingGroups.count : 0).tag(p)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
        } detail: {
            if !model.ready { StartupView().navigationTitle((page ?? .checkup).rawValue) }
            else {
                switch page ?? .checkup {
                case .checkup: CheckupView { p in page = p }
                case .feed: FeedView()
                case .context: ContextView()
                case .inventory: InventoryView(open: expanded)
                }
            }
        }
        .onAppear { model.reload(); follow() }
        .onChange(of: page) { model.reload() }
        .onChange(of: model.jump) { follow() }
        .failureAlert($model.error)
    }

    private func follow() { if jumped != model.jump { jumped = model.jump; page = model.jumpTo } }
}

// MARK: 动态

struct FeedView: View {
    @EnvironmentObject var model: AppModel
    /// The stories on screen when the dialog opened. Anything that arrives later is not part of the answer.
    private struct Bulk { var keep: Bool; var groups: [IncidentGroup] }
    @State private var bulk: Bulk?

    private var groups: [IncidentGroup] { model.groups }
    private var current: IncidentGroup? { groups.first { g in model.selected.map(g.ids.contains) ?? false } ?? model.pendingGroups.first ?? groups.first }

    var body: some View {
        Group {
            if groups.isEmpty {
                ContentUnavailableView {
                    Label("还没有改动记录", systemImage: "tray")
                } description: {
                    Text("正在监控 \(model.snap.targetCount) 个位置，新的配置改动会记在这里。")
                } actions: {
                    if model.snap.helper?.state != .running { SourceSettingsButton() }
                }
            } else {
                HSplitView {
                    list.frame(minWidth: 260, idealWidth: 310, maxWidth: 340)
                    Group { if let g = current { GroupDetail(group: g).id(g.incidents.min { $0.time < $1.time }!.id) } }
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                }
            }
        }
        .navigationTitle("动态")
        .toolbar {
            if model.pendingGroups.count > 1 {
                Menu {
                    Button("全部保留…") { bulk = Bulk(keep: true, groups: model.pendingGroups) }
                    Button("全部撤回…") { bulk = Bulk(keep: false, groups: model.pendingGroups) }
                } label: { Label("全部处理", systemImage: "checklist") }
                    .menuIndicator(.hidden)
            }
        }
        // Pin the story being read, so it stays put (with its undo button) after it is dealt with.
        .onChange(of: current?.id, initial: true) { if let c = current, model.selected.map(c.ids.contains) != true { model.selected = c.id } }
        .confirmationDialog(bulk.map { "\($0.keep ? "保留" : "撤回")这 \($0.groups.count) 条改动？" } ?? "",
                            isPresented: Binding(get: { bulk != nil }, set: { if !$0 { bulk = nil } }), presenting: bulk) { b in
            let ids = b.groups.flatMap(\.ids)
            if b.keep { Button("全部保留") { model.keep(ids) } }
            else { Button("全部撤回", role: .destructive) { model.revert(ids, who: "\(b.groups.count) 个来源") } }
        } message: { b in
            Text(b.groups.prefix(6).map { "\($0.names)：\($0.headline)" }.joined(separator: "\n") + (b.groups.count > 6 ? "\n另有 \(b.groups.count - 6) 条" : "")
                + (b.keep ? "" : "\n\n移走的文件会放进隔离区，之后可以撤销。"))
        }
    }

    private var list: some View {
        let done = groups.filter { $0.status != .pending }
        let icons = groups.contains { ActorIcon.shows($0.actor) }
        return List(selection: Binding(get: { current?.id }, set: { model.selected = $0 })) {
            if !model.pendingGroups.isEmpty { Section("待处理") { ForEach(model.pendingGroups) { row($0, icon: icons) } } }
            if !done.isEmpty { Section("处理过的") { ForEach(done) { row($0, icon: icons) } } }
        }
    }

    /// Handled rows step back by weight, not by fading: they stay readable when selected.
    private func row(_ g: IncidentGroup, icon: Bool) -> some View {
        let done = g.status != .pending
        return HStack(alignment: .top, spacing: 8) {
            if icon { ActorIcon(name: g.actor).opacity(done ? 0.6 : 1) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(g.names).font(done ? .body : .headline).foregroundStyle(done ? .secondary : .primary).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(g.time.ago).font(.caption).foregroundStyle(.secondary)
                }
                Text(g.headline.keepingCounts).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                if g.status != .pending { Text(g.status.title).font(.caption).foregroundStyle(.secondary) }
                else if !g.confirmed { Certainty(group: g).font(.caption) }
            }
        }
        .padding(.vertical, 5)
        .tag(g.id)
    }
}

extension Incident.Status {
    var title: String {
        switch self {
        case .pending: "待处理"
        case .kept: "已保留"
        case .trusted: "来自信任的来源"
        case .reverted: "已撤回"
        case .autoReverted: "已自动撤回"
        }
    }
}

struct GroupDetail: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var still
    let group: IncidentGroup
    @State private var why: Bool
    init(group: IncidentGroup) { self.group = group; _why = State(initialValue: !group.confirmed) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                heading
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(group.incidents.enumerated()), id: \.element.id) { i, inc in
                        if i > 0 { Divider().padding(.vertical, 14) }
                        IncidentBlock(incident: inc, alone: group.incidents.count == 1, who: group.names)
                    }
                }
                // Evidence for the curious; open by itself only when the source is a guess.
                DisclosureGroup(isExpanded: $why) { source.padding(.top, 8) } label: {
                    Text("来源依据").font(.headline).foregroundStyle(.secondary)
                }
            }
            .padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.background)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                if ActorIcon.shows(group.actor) { ActorIcon(name: group.actor, size: 40) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.names).font(.title2.weight(.semibold)).textSelection(.enabled)
                    Text(group.headline.keepingCounts).font(.title3).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if !group.confirmed { Certainty(group: group); Text("·") }
                        Text(group.first.offline ? "检测器没开时改的，\(stamp) 发现" : stamp)
                    }
                    .font(.callout).foregroundStyle(.secondary).padding(.top, 2)
                }
            }
            decision
        }
    }

    /// The decision and its outcome share one place, so the result appears where the eye already is.
    private var decision: some View {
        HStack(spacing: 10) {
            switch group.status {
            case .pending:
                Button("保留") { model.keep(group.ids, who: group.names) }
                Button(role: .destructive) { model.revert(group.ids, who: group.names) } label: { Text("撤回").foregroundStyle(Color.waste) }
                if let c = group.first.culprits.first, group.confirmed, group.first.culprits.count == 1 {
                    Menu {
                        Button("信任「\(c.label)」，以后不再提醒") { model.setRule(c, .trust, for: group.ids) }
                        Button("拉黑「\(c.label)」，以后自动撤回") { model.setRule(c, .block, for: group.ids) }
                    } label: { Image(systemName: "ellipsis").accessibilityLabel("以后怎么处理") }
                        .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize().help("以后遇到它怎么办")
                }
            default:
                Label(group.status.title, systemImage: "checkmark").foregroundStyle(.secondary)
                if group.status.isReverted { Button("撤销") { model.restore(group.ids) } }
                else if group.status == .kept { Button("撤销") { model.undo(.init(ids: group.ids, who: group.names, kept: true)) } }
                if let next = model.pendingGroups.first {
                    Spacer().frame(width: 8)
                    Button("下一条：\(next.names)") { model.selected = next.id }.buttonStyle(.link)
                }
            }
        }
        .controlSize(.large)
        .id(group.status)
        .transition(.opacity)
        .animation(still ? nil : .easeOut(duration: 0.15), value: group.status)
    }

    @ViewBuilder private var source: some View {
        if group.first.culprits.isEmpty {
            HStack { Text("没有线索。").foregroundStyle(.secondary); SourceSettingsButton() }
        }
        ForEach(group.first.culprits, id: \.key) { c in
            if c.confirmed {
                // Who wrote the file first, then who launched it.
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(c.detail.components(separatedBy: " ← ").enumerated()), id: \.offset) { i, step in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(i == 0 ? "写入" : "启动者").font(.caption).foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                            Text(step).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            } else { Text("\(c.label)：\(c.detail)").foregroundStyle(.secondary) }
        }
    }

    private var stamp: String { group.time.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN"))) }
}

/// One place that was written to.
struct IncidentBlock: View {
    @EnvironmentObject var model: AppModel
    let incident: Incident
    let alone: Bool
    let who: String

    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Where, quietly; what changed is the part to read.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Place.name(incident.path)).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Button(short(incident.path)) { reveal(incident.path) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .font(.subheadline.monospaced()).lineLimit(1).truncationMode(.head).help("打开目录：" + incident.path)
                Spacer()
                if !alone, incident.status == .pending {
                    Menu {
                        Button("只保留这一处") { model.keep([incident.id], who: who) }
                        Button("只撤回这一处") { model.revert([incident.id], who: who) }
                    } label: { Image(systemName: "ellipsis").accessibilityLabel("单独处理") }
                        .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                        .opacity(hover ? 1 : 0)
                }
            }
            if let note = incident.note { Label(note, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.waste) }
            if incident.diff.isEmpty { ForEach(incident.changes) { change($0) } } else { diff }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }

    private func change(_ c: Change) -> some View {
        let parts = c.summary.components(separatedBy: " → ")
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(c.verb.title) \(parts[0].hasPrefix(c.category.title) ? "" : c.category.title + " ")\(parts[0])").fontWeight(.medium)
                if parts.count > 1 {
                    Text(parts.dropFirst().joined(separator: " → ")).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    private var diff: some View {
        VStack(alignment: .leading, spacing: 2) {
            // A bare "+" is just the blank line before the addition.
            ForEach(Array(incident.diff.enumerated()).filter { $0.element.trimmingCharacters(in: .whitespaces) != "+" }, id: \.offset) { _, line in
                Text(line).foregroundStyle(line.hasPrefix("+") ? .primary : .secondary).strikethrough(line.hasPrefix("- "), color: .secondary)
            }
        }
        .font(.callout.monospaced()).textSelection(.enabled)
    }
}
