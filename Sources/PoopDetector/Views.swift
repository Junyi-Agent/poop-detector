import PoopCore
import SwiftUI

struct MainView: View {
    enum Page: String, CaseIterable, Identifiable {
        case feed = "动态", context = "上下文", inventory = "文件清单"
        var id: String { rawValue }
        var icon: String {
            switch self { case .feed: "tray"; case .context: "chart.bar.xaxis"; case .inventory: "list.bullet.indent" }
        }
    }
    @EnvironmentObject var model: AppModel
    @State private var page: Page?
    @State private var jumped = 0
    private let expanded: Set<String>
    /// `expanded` opens inventory owners up front.
    init(page: Page = .feed, expanded: Set<String> = []) { _page = State(initialValue: page); self.expanded = expanded }

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { p in
                Label(p.rawValue, systemImage: p.icon).badge(p == .feed ? model.pendingGroups.count : 0).tag(p)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
        } detail: {
            if !model.ready { StartupView().navigationTitle((page ?? .feed).rawValue) }
            else {
                switch page ?? .feed {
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

    private func follow() { if jumped != model.jump { jumped = model.jump; page = .feed } }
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
                    Label { Text("还没人拉屎") } icon: { PoopShape().fill(.tertiary).frame(width: 64, height: 58) }
                } description: {
                    Text("正在盯着 \(model.snap.targetCount) 个位置。谁动了它们，都会记在这里。")
                } actions: {
                    if model.snap.helper?.state != .running { SourceSettingsButton() }
                }
            } else {
                HSplitView {
                    list.frame(minWidth: 260, idealWidth: 310, maxWidth: 340)
                    Group { if let g = current { GroupDetail(group: g).id(g.id) } }
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                }
            }
        }
        .navigationTitle("动态")
        .toolbar {
            if model.pendingGroups.count > 1 {
                Menu {
                    Button("全部留着…") { bulk = Bulk(keep: true, groups: model.pendingGroups) }
                    Button("全部铲掉…") { bulk = Bulk(keep: false, groups: model.pendingGroups) }
                } label: { Label("全部处理", systemImage: "ellipsis") }
                    .menuIndicator(.hidden)
            }
        }
        // Pin the story being read, so it stays put (with its undo button) after it is dealt with.
        .onChange(of: current?.id, initial: true) { if let c = current, model.selected.map(c.ids.contains) != true { model.selected = c.id } }
        .confirmationDialog(bulk.map { "\($0.keep ? "留着" : "铲掉")这 \($0.groups.count) 条改动？" } ?? "",
                            isPresented: Binding(get: { bulk != nil }, set: { if !$0 { bulk = nil } }), presenting: bulk) { b in
            let ids = b.groups.flatMap(\.ids)
            if b.keep { Button("全部留着") { model.keep(ids) } }
            else { Button("全部铲掉", role: .destructive) { model.revert(ids, who: "\(b.groups.count) 个来源") } }
        } message: { b in
            Text(b.groups.prefix(6).map { "\($0.names)：\($0.headline)" }.joined(separator: "\n") + (b.groups.count > 6 ? "\n另有 \(b.groups.count - 6) 条" : "")
                + (b.keep ? "" : "\n\n移走的文件会放进隔离区，之后可以撤销。"))
        }
    }

    private var list: some View {
        let done = groups.filter { $0.status != .pending }
        return List(selection: Binding(get: { current?.id }, set: { model.selected = $0 })) {
            if !model.pendingGroups.isEmpty { Section("待处理") { ForEach(model.pendingGroups) { row($0) } } }
            if !done.isEmpty { Section("处理过的") { ForEach(done) { row($0) } } }
        }
    }

    private func row(_ g: IncidentGroup) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ActorIcon(name: g.actor, confirmed: g.confirmed)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(g.names).font(.headline).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(g.time.ago).font(.caption).foregroundStyle(.secondary)
                }
                Text(g.headline).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                if g.status != .pending { Text(g.status.title).font(.caption).foregroundStyle(.tertiary) }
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
        case .kept: "留着了"
        case .trusted: "来自信任的来源"
        case .reverted: "已铲掉"
        case .autoReverted: "已自动铲掉"
        }
    }
}

struct GroupDetail: View {
    @EnvironmentObject var model: AppModel
    let group: IncidentGroup

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                heading
                VStack(alignment: .leading, spacing: 12) {
                    Text("改了什么").font(.headline)
                    ForEach(group.incidents) { IncidentBlock(incident: $0, alone: group.incidents.count == 1, who: group.names) }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("谁干的").font(.headline)
                    source
                }
            }
            .padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.background)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                ActorIcon(name: group.actor, confirmed: group.confirmed, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.names).font(.title.bold()).textSelection(.enabled)
                    Text(group.headline).font(.title3).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Certainty(group: group)
                        Text("·")
                        Text(group.first.offline ? "检测器没开时改的，\(stamp) 发现" : stamp)
                    }
                    .foregroundStyle(.secondary).padding(.top, 1)
                }
            }
            HStack(spacing: 8) {
                switch group.status {
                case .pending:
                    Button("留着") { model.keep(group.ids) }
                    Button("铲掉") { model.revert(group.ids, who: group.names) }.buttonStyle(.borderedProminent).tint(.red)
                    if let c = group.first.culprits.first, group.confirmed, group.first.culprits.count == 1 {
                        Spacer().frame(width: 8)
                        Menu("以后…") {
                            Button("信任「\(c.label)」，不再提醒") { model.setRule(c, .trust, for: group.ids) }
                            Button("拉黑「\(c.label)」，自动铲掉") { model.setRule(c, .block, for: group.ids) }
                        }.fixedSize()
                    }
                case .reverted, .autoReverted:
                    Label(group.status.title, systemImage: "checkmark").foregroundStyle(.secondary)
                    Button("撤销") { model.restore(group.ids) }
                case .kept, .trusted:
                    Label(group.status.title, systemImage: "checkmark").foregroundStyle(.secondary)
                }
            }
            .controlSize(.large)
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(Place.name(incident.path)).fontWeight(.semibold)
                Button(short(incident.path)) { reveal(incident.path) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.head).help("在访达中显示 " + incident.path)
                Spacer()
                if !alone, incident.status == .pending {
                    Menu {
                        Button("只留着这一处") { model.keep([incident.id]) }
                        Button("只铲掉这一处") { model.revert([incident.id], who: who) }
                    } label: { Image(systemName: "ellipsis").accessibilityLabel("单独处理") }
                        .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                }
            }
            if let note = incident.note { Label(note, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.waste) }
            if incident.diff.isEmpty { ForEach(incident.changes) { change($0) } } else { diff }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func change(_ c: Change) -> some View {
        let parts = c.summary.components(separatedBy: " → ")
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: c.category.symbol).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(c.verb.title) \(parts[0].hasPrefix(c.category.title) ? "" : c.category.title + " ")\(parts[0])")
                if parts.count > 1 {
                    Text(parts.dropFirst().joined(separator: " → ")).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    private var diff: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(incident.diff.enumerated()), id: \.offset) { _, line in
                Text(line).foregroundStyle(line.hasPrefix("+") ? .primary : .secondary).strikethrough(line.hasPrefix("- "), color: .secondary)
            }
        }
        .font(.callout.monospaced()).textSelection(.enabled)
    }
}
