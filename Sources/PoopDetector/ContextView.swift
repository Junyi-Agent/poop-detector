import PoopCore
import SwiftUI

/// How the per-session budget is split. Order is fixed, so a slice never changes colour or place.
enum Slice: String, CaseIterable, Identifiable {
    case remove = "建议卸载", watch = "再看看", keep = "在用", prompt = "说明文件", host = "自带"
    var id: String { rawValue }
    var fill: Color {
        switch self {
        case .remove: .waste
        case .watch: .doubt
        case .keep: Color(light: 0x6E6E73, dark: 0x8E8E93)
        case .prompt: Color(light: 0xA1A1A6, dark: 0x727277)
        case .host: Color(light: 0xCFCFD4, dark: 0x5A5A60)
        }
    }
}

struct ContextView: View {
    @EnvironmentObject var model: AppModel
    @State private var agent = AgentKind.claude
    @State private var filter: Slice?
    @State private var selected: String?
    @State private var inspecting = true
    @State private var adviceOpen = false
    @State private var query = ""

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
                } label: { Label("让 Agent 分析", systemImage: "text.magnifyingglass").labelStyle(.titleAndIcon) }
                    .disabled(model.report == nil || model.asking != nil)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.diagnose() } label: { Label("重新统计", systemImage: "arrow.clockwise") }.disabled(model.scanning != nil)
                Button { inspecting.toggle() } label: { Label("详情", systemImage: "sidebar.trailing") }
            }
        }
    }

    private func content(_ r: DoctorReport) -> some View {
        let rows = shown(r)
        let longest = max(rows.map(r.share).max() ?? 1, 1)
        return VStack(spacing: 0) {
            BudgetHeader(report: r, agent: agent, units: all, slice: slice, filter: $filter, shown: rows)
            adviceRow
            Divider()
            if rows.isEmpty {
                ContentUnavailableView(query.isEmpty ? "这一类是空的" : "没有匹配的内容", systemImage: "line.3.horizontal.decrease")
            } else {
                Table(rows, selection: $selected) {
                    TableColumn("名称") { u in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(display(u)).lineLimit(1).truncationMode(.middle)
                            Text(origin(u)).font(.caption).foregroundStyle(.secondary)
                        }.help(u.name)
                    }.width(min: 130, ideal: 190)
                    TableColumn("平均每次会话 token") { u in bar(r.share(u), longest, slice(u), known: u.tokens != nil) }.width(min: 150, ideal: 230)
                    TableColumn("近 \(r.days) 天") { u in usage(u) }.width(min: 96, ideal: 120)
                    TableColumn("建议") { u in verdict(u) }.width(min: 76, ideal: 84)
                }
            }
        }
        .frame(minWidth: 520)
        // The inspector only ever shows the highlighted row.
        .onChange(of: rows.map(\.id), initial: true) { _, ids in if !ids.contains(selected ?? "") { selected = ids.first } }
        .inspector(isPresented: $inspecting) {
            UnitInspector(unit: rows.first { $0.id == selected }, report: r).inspectorColumnWidth(min: 240, ideal: 290, max: 400)
        }
    }

    private func display(_ u: ContextUnit) -> String {
        u.kind == .plugin ? u.name.components(separatedBy: "@")[0] : short(u.name)
    }

    private func origin(_ u: ContextUnit) -> String {
        let market = u.kind == .plugin ? u.name.components(separatedBy: "@").dropFirst().joined(separator: "@") : ""
        return market.isEmpty ? u.kind.title : "\(u.kind.title) · \(market)"
    }

    private func bar(_ value: Int, _ longest: Int, _ s: Slice, known: Bool) -> some View {
        HStack(spacing: 8) {
            if known {
                GeometryReader { g in
                    UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3).fill(s.fill)
                        .frame(width: value == 0 ? 0 : max(2, g.size.width * CGFloat(value) / CGFloat(longest)), height: 10)
                        .frame(maxHeight: .infinity, alignment: .center)
                }
                Text(value.formatted()).monospacedDigit().frame(width: 44, alignment: .trailing)
            } else { Text("日志里没有记录").foregroundStyle(.tertiary) }
        }
    }

    @ViewBuilder private func usage(_ u: ContextUnit) -> some View {
        if u.kind == .prompt { Text("载入 \(u.loaded) 次").foregroundStyle(.secondary) }
        else {
            VStack(alignment: .leading, spacing: 1) {
                Text("用了 \(u.uses) 次").monospacedDigit()
                Text("载入 \(u.loaded) 次").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func verdict(_ u: ContextUnit) -> some View {
        let s = slice(u)
        switch s {
        case .remove, .watch:
            HStack(spacing: 6) {
                Image(systemName: s == .remove ? "xmark.circle.fill" : "questionmark.circle.fill")
                    .symbolRenderingMode(.palette).foregroundStyle(.white, s.fill)
                Text(s.rawValue)
            }
        case .keep: Text("保留").foregroundStyle(.secondary)
        default: Text("—").foregroundStyle(.tertiary)
        }
    }

    /// Optional second opinion; takes no room until there is one.
    @ViewBuilder private var adviceRow: some View {
        if let a = model.asking {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("\(a.title) 正在分析，可能要几分钟…").foregroundStyle(.secondary); Spacer() }
                .padding(.horizontal, 20).padding(.bottom, 12)
        } else if let a = model.advice {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(a.by.title) 的总体意见").fontWeight(.medium).layoutPriority(1)
                Text(a.summary).foregroundStyle(.secondary).lineLimit(adviceOpen ? nil : 1).textSelection(.enabled)
                Spacer(minLength: 8)
                Button(adviceOpen ? "收起" : "展开") { adviceOpen.toggle() }.buttonStyle(.link)
            }
            .padding(.horizontal, 20).padding(.bottom, 12)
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
    @State private var copied = false

    private struct Piece: Identifiable { var slice: Slice; var tokens: Int; var id: Slice { slice } }

    var body: some View {
        let total = report.tokens(agent)
        let pieces = Slice.allCases.map { s in Piece(slice: s, tokens: units.filter { slice($0) == s }.reduce(0) { $0 + report.share($1) }) }.filter { $0.tokens > 0 }
        let sum = max(pieces.reduce(0) { $0 + $1.tokens }, 1)
        let advised = units.filter { slice($0) == .remove }.count
        let commands = shown.compactMap(\.removal)
        let saving = pieces.first { $0.slice == .remove }?.tokens ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("约 \(total.formatted())").font(.system(.largeTitle, weight: .bold)).monospacedDigit()
                        Text("token / 会话").font(.title3).foregroundStyle(.secondary)
                    }
                    Text(saving == 0 ? "没有建议卸载的，都留着吧" : "其中 \(saving.formatted()) 可以省下来，占 \(saving * 100 / sum)%").font(.title3)
                    Text("\(agent.title) 近 \(report.days) 天 \(report.sessions[agent] ?? 0) 次会话的平均值，按字数估算，不含已停用的").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                // Look first, then copy exactly the rows on screen.
                if filter == .remove, !commands.isEmpty {
                    Button(copied ? "已复制" : "复制这 \(commands.count) 条卸载命令") {
                        model.copy(commands.joined(separator: "\n"))
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).help("只复制，不会替你执行")
                } else if filter != .remove, advised > 0 {
                    Button("查看 \(advised) 项建议") { filter = .remove }.buttonStyle(.borderedProminent).controlSize(.large)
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
                            .help("\(p.slice.rawValue)：约 \(p.tokens.formatted()) token，\(p.tokens * 100 / sum)%")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .frame(height: 20).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                legend(pieces)
                VStack(alignment: .leading, spacing: 4) { legend(Array(pieces.prefix(3))); legend(Array(pieces.dropFirst(3))) }
            }
            .padding(.leading, -6)
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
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
    let report: DoctorReport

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
                    if u.removal != nil || u.path != nil {
                        HStack {
                            if let c = u.removal { Button("复制卸载命令") { model.copy(c) }.help(c) }
                            if let p = u.path { Button("在访达中显示") { reveal(p) } }
                        }.controlSize(.small)
                    }
                    if !u.parts.isEmpty { parts(u) }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else { Text("选一项查看详情").foregroundStyle(.secondary).padding(40) }
        }
    }

    private func facts(_ u: ContextUnit) -> String {
        guard let t = u.tokens else { return "日志里没有记录占用" }
        let last = u.lastUsed.map { "。最后一次使用是 " + $0.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN"))) } ?? ""
        return "载入时占 \(t.formatted()) token，\(report.sessions[u.agent] ?? 0) 次会话里载入了 \(u.loaded) 次，平均每次 \(report.share(u).formatted())" + last
    }

    private func opinion(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).fontWeight(.semibold)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func parts(_ u: ContextUnit) -> some View {
        let used = u.parts.filter { $0.uses > 0 }.count
        let longest = max(u.parts.map(\.tokens).max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 8) {
            Text(u.kind == .prompt ? "\(u.parts.count) 个文件" : "\(u.parts.count) 个组成部分，用过 \(used) 个").fontWeight(.semibold)
            ForEach(u.parts.sorted { ($0.uses, $0.tokens) > ($1.uses, $1.tokens) }) { p in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(u.kind == .prompt ? p.name : p.name.components(separatedBy: ":").last!).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if p.uses > 0 { Text("用了 \(p.uses) 次").fontWeight(.medium) }
                        Text("\(p.tokens)").monospacedDigit().foregroundStyle(.secondary)
                    }
                    if !p.about.isEmpty { Text(p.about).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    GeometryReader { g in
                        Capsule().fill(p.uses > 0 ? Slice.keep.fill : Slice.host.fill).frame(width: max(2, g.size.width * CGFloat(p.tokens) / CGFloat(longest)))
                    }.frame(height: 3)
                }
                .font(.callout).help(p.about)
            }
        }
    }
}
