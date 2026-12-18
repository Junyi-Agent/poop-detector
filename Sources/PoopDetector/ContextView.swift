import PoopCore
import SwiftUI

/// How the per-session budget is split. Order is fixed, so a slice never changes colour or place.
enum Slice: String, CaseIterable, Identifiable {
    case remove = "建议移除", watch = "待评估", keep = "在用", prompt = "说明文件", host = "自带"
    var id: String { rawValue }
    var fill: Color {
        switch self {
        // One muted hue for advice, a lighter step of it for "not sure", greys for the rest.
        // Red stays reserved for errors and destructive actions. Validated for colour-blind separation in both appearances.
        case .remove: Color(light: 0xB8673A, dark: 0xD4855A)
        case .watch: Color(light: 0xD9A07A, dark: 0x8F5D3E)
        case .keep: Color(light: 0x6E6E73, dark: 0x9A9AA0)
        case .prompt: Color(light: 0xA1A1A6, dark: 0x727277)
        case .host: Color(light: 0xCFCFD4, dark: 0x5A5A60)
        }
    }
}

struct ContextView: View {
    @EnvironmentObject var model: AppModel
    @State private var agent = AgentKind.claude
    @State private var filter: Slice?
    @State private var selection: Set<String> = []
    @State private var inspecting = false
    @State private var sized = false
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var adviceOpen = false
    @State private var query = ""
    #if DEBUG
    /// Screenshots: arrive with this many advised rows chosen.
    nonisolated(unsafe) static var debugSelect = 0
    /// Screenshots: arrive with this row chosen, on its agent's tab.
    nonisolated(unsafe) static var debugPick: (AgentKind, String)?
    nonisolated(unsafe) static var debugFilter: Slice?
    #endif

    private var all: [ContextUnit] { (model.report?.units ?? []).filter { $0.agent == agent && !$0.disabled } }
    private func slice(_ u: ContextUnit) -> Slice {
        switch u.kind {
        case .host: .host
        case .prompt: .prompt
        default: switch model.verdict(u) { case .remove: .remove; case .watch: .watch; default: .keep }
        }
    }
    private func shown(_ r: DoctorReport) -> [ContextUnit] {
        all.filter { u in
            (filter.map { slice(u) == $0 } ?? (u.kind != .host)) && (query.isEmpty || u.name.localizedCaseInsensitiveContains(query))
        }.sorted { (r.share($0), $0.name) > (r.share($1), $1.name) }
    }

    var body: some View {
        Group {
            if let r = model.report {
                if (r.sessions[agent] ?? 0) == 0 {
                    ContentUnavailableView("没有 \(agent.title) 的会话记录", systemImage: "chart.bar.xaxis", description: Text("近 \(r.days) 天用过之后，这里会显示每次会话带了些什么。"))
                } else { content(r) }
            } else {
                VStack(spacing: 10) { ProgressView(); Text(model.scanning ?? "准备中…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("上下文")
        .task(id: model.ready) { if model.ready, model.report == nil { model.diagnose() } }
        .onChange(of: agent) { filter = nil }
        .onAppear {
            if model.preset == .remove { filter = .remove; model.preset = nil }
            #if DEBUG
            if let f = Self.debugFilter { DispatchQueue.main.async { filter = f } }
            if let (a, n) = Self.debugPick, let u = model.report?.units.first(where: { $0.agent == a && $0.name == n }) {
                DispatchQueue.main.async { agent = a; filter = nil; selection = [u.id]; inspecting = true }
            }
            if Self.debugSelect > 0, let r = model.report {
                let ids = all.filter { slice($0) == .remove }.sorted { r.share($0) > r.share($1) }.prefix(Self.debugSelect).map(\.id)
                DispatchQueue.main.async { filter = .remove; selection = Set(ids) }
            }
            #endif
            if let a = model.presetAgent { agent = a; model.presetAgent = nil; DispatchQueue.main.async { filter = .remove } }
        }
        // Measured around the inspector, so its own width never decides whether it opens.
        // Wide windows start with it open; narrow ones keep the table readable.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
            guard !sized, w > 0 else { return }
            sized = true
            inspecting = w > 900
            #if DEBUG
            if Self.debugPick != nil { inspecting = true }
            #endif
        }
        .searchable(text: $query, prompt: "名称")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Agent", selection: $agent) { ForEach(AgentKind.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Section("用你的额度，只发送名称、说明、路径和次数") {
                        ForEach(AgentKind.allCases, id: \.self) { a in Button("用 \(a.title)") { model.ask(a) } }
                    }
                } label: { Text("让 Agent 分析") }
                    .disabled(model.report == nil || model.asking != nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { inspecting.toggle() } label: { Label("详情", systemImage: "sidebar.trailing") }
            }
        }
    }

    private func content(_ r: DoctorReport) -> some View {
        let rows = shown(r)
        // One scale per agent, so a filter never makes the same cost look bigger.
        let longest = max(all.filter { $0.kind != .host }.map(r.share).max() ?? 1, 1)
        return VStack(spacing: 0) {
            BudgetHeader(report: r, agent: agent, units: all, slice: slice, filter: $filter, shown: rows,
                         selected: rows.filter { selection.contains($0.id) })
            adviceRow
            Divider()
            if rows.isEmpty {
                ContentUnavailableView(query.isEmpty ? "这一类是空的" : "没有匹配的内容", systemImage: "line.3.horizontal.decrease")
            } else {
                Table(rows, selection: $selection) {
                    TableColumn("名称") { u in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(display(u)).lineLimit(1).truncationMode(.middle)
                            Text(origin(u)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        }.help(u.path.map { u.name + "\n" + short(model.provenance($0).target ?? $0) } ?? u.name)
                    }.width(min: 130, ideal: 190)
                    TableColumn("每次会话 token") { u in bar(r.share(u), longest, known: u.tokens != nil) }.width(min: 150, ideal: 230)
                    TableColumn("用过 / 载入") { u in usage(u) }.width(min: 80, ideal: 100)
                    TableColumn("建议") { u in
                        // One click per row: the button appears on hover or selection, next to the advice it acts on.
                        VerdictCell(selected: selection.contains(u.id), removable: u.kind != .host && u.kind != .prompt,
                                    switchable: model.switchable(u), act: { model.requestRemoval(units: [u], mode: $0) }) { verdict(u) }
                    }.width(min: 170, ideal: 200)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    let us = rows.filter { ids.contains($0.id) && $0.kind != .host && $0.kind != .prompt }
                    if !us.isEmpty {
                        let sw = us.filter(model.switchable)
                        if !sw.isEmpty { Button(sw.count == 1 ? "停用" : "停用其中 \(sw.count) 项") { model.requestRemoval(units: sw, mode: .disable) } }
                        Button(us.count == 1 ? "删除…" : "删除这 \(us.count) 项…") { model.requestRemoval(units: us) }
                    }
                    let cmds = us.compactMap(\.removal)
                    if !cmds.isEmpty { Button(cmds.count == 1 ? "复制卸载命令" : "复制 \(cmds.count) 条卸载命令") { model.copy(cmds.joined(separator: "\n")) } }
                }
                .onDeleteCommand {
                    let us = rows.filter { selection.contains($0.id) && $0.kind != .host && $0.kind != .prompt }
                    if !us.isEmpty { model.requestRemoval(units: us) }
                }
            }
        }
        .frame(minWidth: 520)
        .withRemovals()

        // The inspector only ever shows the highlighted row.
        .onChange(of: rows.map(\.id), initial: true) { _, ids in
            let kept = selection.intersection(ids)
            if kept != selection { selection = kept.isEmpty ? Set(ids.prefix(1)) : kept }
        }
        .inspector(isPresented: $inspecting) {
            let chosen = rows.filter { selection.contains($0.id) }
            UnitInspector(unit: chosen.count == 1 ? chosen[0] : nil, several: chosen.count > 1 ? chosen : [], report: r)
                .inspectorColumnWidth(min: 240, ideal: 290, max: 400)
                .id(selection)
        }
    }

    private func display(_ u: ContextUnit) -> String {
        u.kind == .plugin ? u.name.components(separatedBy: "@")[0] : short(u.name)
    }

    private func origin(_ u: ContextUnit) -> String {
        if u.kind == .skill, let p = u.path {
            // Who put it there and which folder it is in, the two things a bare name does not say.
            let where_ = short(((model.provenance(p).target ?? p) as NSString).deletingLastPathComponent)
            return [u.kind.title, model.installer(p).map { $0 + " 装的" }, where_].compactMap { $0 }.joined(separator: " · ")
        }
        if u.kind == .host, !u.name.hasSuffix(" 自带") {
            // Two built-ins can share a name (an app's MCP server and its skills), so say which this is.
            return u.id.contains("/host/mcp-") ? "自带 · MCP" : "自带 · Skill 和子代理"
        }
        let market = u.kind == .plugin ? u.name.components(separatedBy: "@").dropFirst().joined(separator: "@") : ""
        return market.isEmpty ? u.kind.title : "\(u.kind.title) · \(market)"
    }

    /// Neutral on purpose: the verdict column carries the judgement, the bar only the size.
    private func bar(_ value: Int, _ longest: Int, known: Bool) -> some View {
        HStack(spacing: 8) {
            if known {
                GeometryReader { g in
                    let fill = Slice.keep.fill.opacity(0.75)
                    if value > longest {
                        // Off the scale (the agent's own built-ins): the bar stops at the column edge with a break,
                        // so it never runs into the numbers and never sets the scale for everything else.
                        HStack(spacing: 3) {
                            Rectangle().fill(fill).frame(width: max(0, g.size.width - 13))
                            UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3).fill(fill).frame(width: 10)
                        }
                        .frame(height: 6).frame(maxHeight: .infinity, alignment: .center)
                        .help("比其他各项大得多，没按比例画")
                    } else {
                        UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3).fill(fill)
                            .frame(width: value == 0 ? 0 : max(2, g.size.width * CGFloat(value) / CGFloat(longest)), height: 6)
                            .frame(maxHeight: .infinity, alignment: .center)
                    }
                }
                .clipped()
                Text(value.formatted()).monospacedDigit().frame(width: 44, alignment: .trailing)
            } else { Text("日志里没有记录").foregroundStyle(.tertiary) }
        }
    }

    private func usage(_ u: ContextUnit) -> some View {
        let used = min(u.usedIn, u.loaded), unlogged = u.usedIn - used
        return (Text(u.kind == .prompt ? "—" : "\(used)").foregroundStyle(u.usedIn > 0 ? .primary : .secondary)
            + Text(" / \(u.loaded)").foregroundStyle(.secondary))
            .monospacedDigit()
            .help(u.kind == .prompt ? "载入 \(u.loaded) 次" : "\(u.loaded) 次会话载入了它，其中 \(used) 次用到"
                  + (unlogged > 0 ? "。另有 \(unlogged) 次会话也用到了它，但日志没记下那些会话载入了什么，没算进来" : "")
                  + (u.uses > u.usedIn ? "。一共调用 \(u.uses) 次" : ""))
    }

    @ViewBuilder private func verdict(_ u: ContextUnit) -> some View {
        let s = slice(u)
        switch s {
        case .remove, .watch:
            // A recommendation, not a failure: a small dot of colour, the words in text colour.
            HStack(spacing: 6) {
                Circle().fill(s.fill).frame(width: 8, height: 8)
                Text(s.rawValue).fontWeight(s == .remove ? .medium : .regular)
            }
        // The same dot slot on every row, so the words start at one edge.
        case .keep: HStack(spacing: 6) { Color.clear.frame(width: 8, height: 8); Text("保留").foregroundStyle(.secondary) }
        default: HStack(spacing: 6) { Color.clear.frame(width: 8, height: 8); Text("—").foregroundStyle(.tertiary) }
        }
    }

    /// Optional second opinion; takes no room until there is one.
    @ViewBuilder private var adviceRow: some View {
        if let a = model.asking {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("\(a.title) 正在分析，可能要几分钟…").foregroundStyle(.secondary); Spacer() }
                .padding(.horizontal, 24).padding(.bottom, 12)
        } else if let a = model.advice {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(a.by.title) 对两个 Agent 的意见").fontWeight(.medium).layoutPriority(1)
                    .help("这条意见是 \(a.by.title) 一次看完 Claude Code 和 Codex 两边后写的，所以两个标签页显示的是同一段")
                Text(a.summary).foregroundStyle(.secondary).lineLimit(adviceOpen ? nil : 1).textSelection(.enabled)
                Spacer(minLength: 8)
                Button(adviceOpen ? "收起" : "展开") { adviceOpen.toggle() }.buttonStyle(.link)
            }
            .padding(.horizontal, 24).padding(.bottom, 12)
        }
    }
}

struct BudgetHeader: View {
    @EnvironmentObject var model: AppModel
    let report: DoctorReport
    let agent: AgentKind
    let units: [ContextUnit]
    let slice: (ContextUnit) -> Slice
    @Binding var filter: Slice?

    let shown: [ContextUnit]
    let selected: [ContextUnit]
    @Environment(\.accessibilityReduceMotion) private var still

    private struct Piece: Identifiable { var slice: Slice; var tokens: Int; var id: Slice { slice } }

    var body: some View {
        let total = report.tokens(agent)
        let pieces = Slice.allCases.map { s in Piece(slice: s, tokens: units.filter { slice($0) == s }.reduce(0) { $0 + report.share($1) }) }.filter { $0.tokens > 0 }
        let sum = max(pieces.reduce(0) { $0 + $1.tokens }, 1)
        let advised = units.filter { slice($0) == .remove }.count
        let commands = shown.compactMap(\.removal)
        let saving = pieces.first { $0.slice == .remove }?.tokens ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                // The baseline first: what every session carries. What could go is a share of it.
                VStack(alignment: .leading, spacing: 4) {
                    Text("每次会话约 \(total.formatted()) token").font(.system(size: 20, weight: .semibold)).monospacedDigit()
                        .contentTransition(still ? .identity : .numericText(value: Double(total)))
                    Text(saving > 0 ? "建议移除的约 \(saving.formatted())（\(Int((Double(saving) * 100 / Double(sum)).rounded()))%）" : "没有建议移除的")
                        .monospacedDigit().foregroundStyle(.secondary)
                    // How the number was made, and the way to make it again, side by side.
                    HStack(spacing: 6) {
                        Text("\(agent.title) 近 \(report.days) 天 \(report.sessions[agent] ?? 0) 次会话的平均值，按字数估算，不含已停用的 ·")
                            .foregroundStyle(.secondary)
                        Button(model.scanning == nil ? "重新统计" : "正在统计…") { model.diagnose() }
                            .buttonStyle(.link).disabled(model.scanning != nil)
                    }
                    .font(.caption)
                }
                Spacer()
                // Several rows chosen: act on exactly those. Looking at the advice: act on exactly the rows on screen.
                if selected.count > 1 {
                    Button("删除所选 \(selected.count) 项…") { model.requestRemoval(units: selected) }.buttonStyle(.bordered)
                } else if filter == .remove, !shown.isEmpty {
                    HStack(spacing: 8) {
                        Menu {
                            let sw = shown.filter(model.switchable)
                            Button("只停用能停用的 \(sw.count) 项") { model.requestRemoval(units: sw, mode: .disable) }.disabled(sw.isEmpty)
                            Button("复制 \(commands.count) 条卸载命令") { model.copy(commands.joined(separator: "\n")) }.disabled(commands.isEmpty)
                        } label: { Text("删除这 \(shown.count) 项…") } primaryAction: { model.requestRemoval(units: shown) }
                            .menuStyle(.button).buttonStyle(.bordered).fixedSize()
                    }
                } else if filter != .remove, advised > 0 {
                    Button("查看 \(advised) 项建议") { filter = .remove }.buttonStyle(.bordered)
                }
            }
            GeometryReader { g in
                let room = g.size.width - CGFloat(pieces.count - 1) * 2
                HStack(spacing: 2) {
                    ForEach(pieces) { p in
                        Rectangle().fill(p.slice.fill).opacity(filter == nil || filter == p.slice ? 1 : 0.3)
                            .frame(width: max(3, room * CGFloat(p.tokens) / CGFloat(sum)))
                            .contentShape(Rectangle())
                            .onTapGesture { toggle(p.slice) }
                            .help("\(p.slice.rawValue)：约 \(p.tokens.formatted()) token，\(Int((Double(p.tokens) * 100 / Double(sum)).rounded()))%")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            .frame(height: 8).accessibilityHidden(true)
            .animation(still ? nil : .smooth(duration: 0.3), value: pieces.map(\.tokens))
            .animation(still ? nil : .snappy(duration: 0.2), value: filter)
            ViewThatFits(in: .horizontal) {
                legend(pieces)
                VStack(alignment: .leading, spacing: 4) { legend(Array(pieces.prefix(3))); legend(Array(pieces.dropFirst(3))) }
            }
            .padding(.leading, -6)
        }
        .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 8)
    }

    private func legend(_ pieces: [Piece]) -> some View {
            HStack(spacing: 0) {
                ForEach(pieces) { p in
                    Toggle(isOn: Binding(get: { filter == p.slice }, set: { _ in toggle(p.slice) })) {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2).fill(p.slice.fill).strokeBorder(.quaternary, lineWidth: 0.5).frame(width: 9, height: 9)
                            Text(p.slice.rawValue)
                            Text(p.tokens.formatted()).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.button).buttonStyle(.accessoryBar).help("只看\(p.slice.rawValue)")
                }
            }
            .fixedSize()
    }

    private func toggle(_ s: Slice) { filter = filter == s ? nil : s }
}

struct UnitInspector: View {
    @EnvironmentObject var model: AppModel
    let unit: ContextUnit?
    var several: [ContextUnit] = []
    let report: DoctorReport
    @State private var allParts = false

    var body: some View {
        ScrollView {
            if let u = unit {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(short(u.name)).font(.title3.bold()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Text(facts(u)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let a = model.advice(for: u), let by = model.advice?.by { opinion(by.title + (a.verdict == .none ? "" : "：" + a.verdict.title), a.reason) }
                    opinion("本地规则" + (u.verdict == .none ? "" : "：" + u.verdict.title), u.reason)
                    OriginSection(unit: u)
                    if u.kind != .host, u.kind != .prompt {
                        VStack(alignment: .leading, spacing: 6) {
                            if model.switchable(u) { SwitchState(off: false) }
                            HStack {
                                if model.switchable(u) { Button("停用") { model.requestRemoval(units: [u], mode: .disable) } }
                                Button("删除…", role: .destructive) { model.requestRemoval(units: [u]) }
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                if model.switchable(u) { Text("停用：Agent 不再加载它，配置还留着，在「文件清单」里随时能启用。") }
                                Text(u.kind == .plugin ? "删除：从配置和插件列表里去掉，插件文件移到存放区。"
                                     : u.kind == .skill ? "删除：文件夹移到拉屎检测器的存放区。" : "删除：从配置里去掉这一项。")
                                Text("改之前都会先备份，随时可以撤销。")
                            }
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if let c = u.removal { Button("复制卸载命令") { model.copy(c) }.buttonStyle(.link).font(.caption).help(c) }
                        }
                    }
                    if !u.parts.isEmpty { parts(u) }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else if !several.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    Text("已选 \(several.count) 项").font(.title3.bold())
                    Text("每次会话约 \(several.reduce(0) { $0 + report.share($1) }.formatted()) token").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(several.prefix(12)) { u in Text(short(u.name)).lineLimit(1) }
                        if several.count > 12 { Text("另有 \(several.count - 12) 项").foregroundStyle(.secondary) }
                    }
                    let sw = several.filter(model.switchable)
                    HStack {
                        if !sw.isEmpty { Button("停用 \(sw.count) 项") { model.requestRemoval(units: sw, mode: .disable) } }
                        Button("删除 \(several.count) 项…", role: .destructive) { model.requestRemoval(units: several) }
                    }
                    Text("改之前都会先备份，随时可以撤销。").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else { Text("选一项查看详情").foregroundStyle(.secondary).padding(40) }
        }
    }

    private func facts(_ u: ContextUnit) -> String {
        guard let t = u.tokens else { return "日志里没有记录占用" }
        let last = u.lastUsed.map { "。最后一次使用是 " + $0.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN"))) } ?? ""
        let lead = u.kind == .prompt ? "载入 \(u.loaded) 次" : "\(u.loaded) 次会话载入了它，其中 \(min(u.usedIn, u.loaded)) 次用到"
            + (u.usedIn > u.loaded ? "，另有 \(u.usedIn - u.loaded) 次会话用到但日志没记下载入" : "")
            + (u.uses > u.usedIn ? "（一共调用 \(u.uses) 次）" : "")
        return lead + "。载入时占 \(t.formatted()) token，摊到 \(report.sessions[u.agent] ?? 0) 次会话里平均每次 \(report.share(u).formatted())" + last
    }

    private func opinion(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).fontWeight(.semibold)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func parts(_ u: ContextUnit) -> some View {
        let used = u.parts.filter { $0.uses > 0 }.count
        let sorted = u.parts.sorted { ($0.uses, $0.tokens) > ($1.uses, $1.tokens) }
        let head = allParts ? sorted : Array(sorted.prefix(6))
        return VStack(alignment: .leading, spacing: 8) {
            Text(u.kind == .prompt ? "\(u.parts.count) 个文件" : "\(u.parts.count) 个组成部分，用过 \(used) 个").fontWeight(.semibold)
            ForEach(head) { p in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(u.kind == .prompt ? p.name : p.name.components(separatedBy: ":").last!).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(p.uses > 0 || u.kind == .prompt ? .primary : .secondary)
                        Spacer()
                        if p.uses > 0 { Text("用了 \(p.uses) 次").fontWeight(.medium) }
                        Text("\(p.tokens)").monospacedDigit().foregroundStyle(.tertiary)
                    }
                    if !p.about.isEmpty { Text(p.about).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .font(.callout).help(p.about)
            }
            if sorted.count > head.count || allParts, sorted.count > 6 {
                Button(allParts ? "收起" : "其余 \(sorted.count - head.count) 个") { allParts.toggle() }.buttonStyle(.link).font(.callout)
            }
        }
    }
}

struct VerdictCell<Label: View>: View {
    let selected: Bool
    let removable: Bool
    let switchable: Bool
    let act: (EditMode) -> Void
    @ViewBuilder let label: Label
    @State private var hover = false
    var body: some View {
        HStack(spacing: 6) {
            label
            Spacer(minLength: 4)
            if removable, hover || selected {
                if switchable { Button("停用") { act(.disable) } }
                Button("删除") { act(.delete) }
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}
