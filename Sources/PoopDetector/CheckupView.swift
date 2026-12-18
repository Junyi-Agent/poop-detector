import Charts
import PoopCore
import SwiftUI

/// One row of the trend: what a check found, so the clutter can be seen going up or down.
struct Checkup: Codable {
    var date: Date
    var tokens: Int      // Claude Code, per session
    var saving: Int
    var dead: Int
    var problems: Int
    var suggestions: Int
}

extension AppModel {
    var home: String { ProcessInfo.processInfo.environment["POOP_HOME"] ?? NSHomeDirectory() }

    /// Memory files seen in past sessions, as full paths.
    nonisolated static func projectFiles(_ r: DoctorReport?, home: String) -> [String] {
        (r?.units ?? []).filter { $0.kind == .prompt }.flatMap { u in [u.path].compactMap { $0 } + u.parts.map(\.name) }
            .map { $0.hasPrefix("~/") ? home + $0.dropFirst(1) : $0 }.filter { $0.hasPrefix("/") }
    }

    var openFindings: [Finding] {
        let done = Set(fixes.map(\.id))
        return findings.filter { !dismissed.contains($0.id) && !done.contains($0.id) }
    }
    var deadCount: Int { inventory.filter { !$0.dead.isEmpty }.count }
    var removable: [ContextUnit] {
        (report?.units ?? []).filter { !$0.disabled && $0.kind != .host && $0.kind != .prompt && verdict($0) == .remove }
    }
    var saving: Int { removable.reduce(0) { $0 + (report?.share($1) ?? 0) } }
    /// Things that are wrong now, as opposed to advice. Never added together into one score.
    var problems: Int { pendingGroups.count + deadCount + openFindings.filter { $0.kind == .problem }.count }
    var suggestions: Int { removable.count + openFindings.filter { $0.kind == .suggestion }.count }
    /// Per agent: averages of different agents do not add up.
    func waste(_ a: AgentKind) -> (count: Int, tokens: Int) {
        let list = removable.filter { $0.agent == a }
        return (list.count, list.reduce(0) { $0 + (report?.share($1) ?? 0) })
    }

    func prepareDeep() {
        let r = report, home = home
        Task.detached(priority: .utility) {
            let plan = Review.plan(Lint.files(home: home, projects: Self.projectFiles(r, home: home)))
            await MainActor.run { self.deepPlan = plan }
        }
    }

    /// Local checks first, so their findings show at once; then, if asked, the agent's review.
    func checkup(deep: AgentKind?) {
        guard checking == nil, let engine, let doctor = doctorRef else { return }
        let home = home
        checking = "正在读取历史会话…"
        Task.detached(priority: .userInitiated) {
            let r = doctor.run { done, total in
                if done % 50 == 0 { Task { @MainActor in if self.checking != nil { self.checking = "正在读取历史会话 \(done)/\(total)" } } }
            }
            await MainActor.run { withAnimation(AppModel.motion) { self.report = r }; self.checking = "正在找失效的残留…" }
            let inv = engine.inventory()
            await MainActor.run { withAnimation(AppModel.motion) { self.inventory = inv }; self.checking = "正在对照官方指南检查写法…" }
            let files = Lint.files(home: home, projects: Self.projectFiles(r, home: home))
            let local = Lint.run(files)
            await MainActor.run { withAnimation(AppModel.motion) { self.findings = local } }
            var extra: [Finding] = []
            if let a = deep {
                let plan = Review.plan(files)
                await MainActor.run { self.deepPlan = plan; self.checking = "\(a.title) 正在审阅 \(plan.files.count) 个文件，通常要一两分钟…" }
                do { extra = try Review.run(a, plan) }
                catch { await MainActor.run { self.error = "\(a.title) 没能完成审阅：\(error.localizedDescription)" } }
            }
            let found = local + extra
            await MainActor.run {
                withAnimation(AppModel.motion) { self.findings = found }
                let c = Checkup(date: Date(), tokens: r.tokens(.claude), saving: self.saving, dead: self.deadCount,
                                problems: found.filter { $0.kind == .problem }.count, suggestions: found.filter { $0.kind == .suggestion }.count)
                self.checkups = Array((self.checkups + [c]).suffix(120))
                if let d = try? JSONEncoder().encode(found) {
                    FileManager.default.createFile(atPath: (self.checkupFile as NSString).deletingLastPathComponent + "/findings.json", contents: d, attributes: [.posixPermissions: 0o600])
                }
                if let d = try? JSONEncoder().encode(self.checkups) { FileManager.default.createFile(atPath: self.checkupFile, contents: d, attributes: [.posixPermissions: 0o600]) }
                self.checking = nil
            }
        }
    }

    func apply(_ f: Finding) {
        guard let engine else { return }
        do { _ = try engine.apply(f) } catch { self.error = "没能修改：\(error.localizedDescription)" }
        withAnimation(AppModel.motion) { fixes = engine.fixes() }
    }

    func undoFix(_ id: String) {
        guard let engine else { return }
        do { try engine.undoFix(id) } catch { self.error = "没能撤销：\(error.localizedDescription)" }
        withAnimation(AppModel.motion) { fixes = engine.fixes() }
    }
}

struct CheckupView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var still
    @AppStorage("deepAgent") private var deepAgent = AgentKind.claude.rawValue
    @State private var showDismissed = false
    @State private var confirmDeep = false
    let go: (MainView.Page) -> Void

    private var ran: Bool { !model.checkups.isEmpty || !model.findings.isEmpty }
    private var agent: AgentKind { AgentKind(rawValue: deepAgent) ?? .claude }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !ran, !model.pendingGroups.isEmpty { intrusions.transition(.opacity) }
                hero
                if ran { categories.transition(.opacity) }
                if ran { writing.transition(.opacity) }
                if model.checkups.count >= 2 { trend }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("体检")
        .toolbar {
            // Once the page has results, running again is routine: it moves out of the content.
            if ran {
                ToolbarItem(placement: .primaryAction) {
                    Button("重新体检", systemImage: "arrow.clockwise") { model.checkup(deep: nil) }
                        .keyboardShortcut("r").disabled(model.checking != nil).help("重新体检（只做本地检查，不花 token）")
                }
            }
        }
        .task(id: model.report?.made) { if model.ready { model.prepareDeep() } }
        .confirmationDialog("让 \(agent.title) 审查写法？", isPresented: $confirmDeep) {
            Button("开始审查") { model.checkup(deep: agent) }
        } message: {
            Text(deepMessage)
        }
    }

    // MARK: Hero

    /// A decision someone else forced on the user comes before routine upkeep.
    private var intrusions: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.full").foregroundStyle(.secondary)
            Text("\(model.pendingGroups.count) 个来源改了配置，等你决定保留还是撤回")
            Spacer()
            Button("去处理") { go(.feed) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
    }

    /// The count is the headline; advice is quieter than problems, and how fresh it is quieter still.
    private var hero: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                headline.font(.system(size: 20, weight: .semibold))
                    .contentTransition(.opacity)
                HStack(spacing: 6) {
                    if model.checking != nil { ProgressView().controlSize(.mini) }
                    Text(meta).contentTransition(.opacity)
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !ran, model.checking == nil {
                // Before the first check this is the one thing to do.
                Button("开始体检") { model.checkup(deep: nil) }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut("r")
            }
        }
    }

    private var headline: Text {
        if model.checking != nil { return Text("正在体检…") }
        if !ran { return Text("给 Agent 做个体检") }
        let rest = Text(" · \(model.suggestions) 条建议").fontWeight(.regular).foregroundStyle(.secondary)
        if model.problems + model.suggestions == 0 { return Text("很干净") }
        if model.problems == 0 { return Text("没有问题\(rest)") }
        return Text("\(model.problems) 个问题\(rest)")
    }

    private var meta: String {
        if let stage = model.checking { return stage }
        if !ran { return "找出失效的配置、白占上下文的东西，以及和官方指南不一致的写法。本地检查不花 token，所有修改都能撤销。" }
        let when = model.checkups.last.map { $0.date.ago == "刚刚" ? "刚刚检查" : "\($0.date.ago)检查" } ?? "已检查"
        return when + " · 本地检查不花 token"
    }

    /// Spending the user's quota is its own, explicit act, with the cost beside the button.
    private var deepButton: some View {
        HStack(spacing: 8) {
            // Always say why the button can or cannot be used, in the place the cost goes.
            Group {
                if let p = model.deepPlan {
                    Text(p.files.isEmpty ? "没有可审查的文件" : "约 \(p.tokens.formatted()) token").monospacedDigit()
                } else { Text("正在估算…") }
            }
            .font(.callout).foregroundStyle(.secondary)
            Menu {
                Picker("用哪个 Agent", selection: $deepAgent) {
                    ForEach(AgentKind.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.inline)
            } label: {
                Text("使用 \(agent.title) 审查写法…")
            } primaryAction: { confirmDeep = true }
            .menuStyle(.button).fixedSize()
            .disabled(model.checking != nil || model.deepPlan?.files.isEmpty != false)
        }
        .help("只把你写的说明文件和 Skill 发给它，不发会话内容。它没有任何工具权限。")
    }

    private var deepMessage: String {
        guard let p = model.deepPlan else { return "" }
        return "会把你写的 \(p.files.count) 个说明文件和 Skill 发给 \(agent.title)，不发会话内容，它也没有任何工具权限。大约用掉你自己额度里的 \(p.tokens.formatted()) token，通常要一两分钟。"
    }

    // MARK: Categories

    private var categories: some View {
        VStack(spacing: 0) {
            row("tray", "意外改动", count: model.pendingGroups.count,
                model.pendingGroups.isEmpty ? "没有待处理的" : model.pendingGroups.prefix(3).map(\.names).joined(separator: "、") + " 改了配置") { go(.feed) }
            Divider().padding(.leading, 40)
            row("link", "失效配置", count: model.deadCount,
                model.deadCount == 0 ? "没有找不到目标的配置" : "\(model.deadCount) 项指向已经不在的程序或文件") { model.preset = .dead; go(.inventory) }
            Divider().padding(.leading, 40)
            row("gauge.with.dots.needle.33percent", "低频使用", count: noSessions ? nil : model.removable.count, wasteSummary) {
                // Open the agent with the most to gain; the other one is a tab away.
                model.presetAgent = AgentKind.allCases.max { model.waste($0).tokens < model.waste($1).tokens }
                model.preset = .remove; go(.context)
            }
        }
        .background(.quinary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
    }

    /// Without any session there is nothing to judge use by: say so instead of a reassuring tick.
    private var noSessions: Bool { (model.report?.sessions.values.reduce(0, +) ?? 0) == 0 }

    private var wasteSummary: String {
        if noSessions { return "还没有会话记录，暂时无法评估" }
        let parts = AgentKind.allCases.map { ($0, model.waste($0)) }.filter { $0.1.count > 0 }
        if parts.isEmpty { return "常驻上下文的东西都有在用" }
        return "几乎不用：" + parts.map { a, w in "\(a.title) \(w.count) 项，每次会话约 \(w.tokens.formatted()) token" }.joined(separator: "；")
    }

    private func row(_ symbol: String, _ title: String, count: Int?, _ summary: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.semibold)
                    Text(summary).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                if let count, count == 0 { Image(systemName: "checkmark").foregroundStyle(.tertiary).accessibilityLabel("没有问题") }
                else if count == nil { Text("—").foregroundStyle(.tertiary).accessibilityLabel("无法评估") }
                else if let count { Text("\(count)").font(.system(size: 14, weight: .semibold)).monospacedDigit().contentTransition(still ? .identity : .numericText(value: Double(count))) }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Writing

    private var writing: some View {
        let done = Set(model.fixes.map(\.id))
        let all = model.findings.sorted { a, b in
            (a.kind == .problem ? 0 : 1, a.edit == nil ? 1 : 0, a.path, a.line ?? 0) < (b.kind == .problem ? 0 : 1, b.edit == nil ? 1 : 0, b.path, b.line ?? 0)
        }
        let shown = all.filter { !model.dismissed.contains($0.id) || showDismissed }
        let hidden = all.count - all.filter { !model.dismissed.contains($0.id) }.count
        let openProblems = model.openFindings.filter { $0.kind == .problem }.count
        let openSuggestions = model.openFindings.count - openProblems
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("写法").font(.system(size: 14, weight: .semibold))
                Text(countText(openProblems, openSuggestions)).foregroundStyle(.secondary)
                Spacer()
                deepButton
            }
            if shown.isEmpty {
                Text("检查了 \(model.deepPlan?.files.count ?? 0) 个以上的说明文件和 Skill，没有发现问题。").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { i, f in
                        if i > 0 { Divider().padding(.leading, 26) }
                        FindingRow(finding: f, applied: done.contains(f.id), dismissed: model.dismissed.contains(f.id), open: i == 0 && FindingRow.expandFirst)
                            .transition(still ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            if hidden > 0 {
                Button(showDismissed ? "收起已忽略的" : "已忽略 \(hidden) 条") { withAnimation(AppModel.motion) { showDismissed.toggle() } }
                    .buttonStyle(.link).font(.callout)
            }
        }
    }

    /// The same split as the headline, so the numbers can be traced from the top down.
    private func countText(_ problems: Int, _ suggestions: Int) -> String {
        switch (problems, suggestions) {
        case (0, 0): "和官方指南没有出入"
        case (0, _): "\(suggestions) 条建议"
        case (_, 0): "\(problems) 个问题"
        default: "\(problems) 个问题 · \(suggestions) 条建议"
        }
    }

    // MARK: Trend

    /// Entropy, made concrete: what each session carries, check after check. Grey, because more is not wrong by itself.
    private var trend: some View {
        let points = model.checkups.suffix(30)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("每次会话带的上下文").font(.system(size: 14, weight: .semibold))
                Spacer()
                if let a = points.first, let b = points.last {
                    Text("\(a.tokens.formatted()) → \(b.tokens.formatted()) token").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Chart(Array(points), id: \.date) { c in
                LineMark(x: .value("时间", c.date), y: .value("token", c.tokens)).foregroundStyle(.secondary).lineStyle(.init(lineWidth: 2))
                PointMark(x: .value("时间", c.date), y: .value("token", c.tokens)).foregroundStyle(.secondary).symbolSize(24)
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 2)) }
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 3)) { AxisValueLabel(format: .dateTime.month().day()) } }
            .frame(height: 72)
        }
    }
}

/// One finding: the claim first; evidence, the proposed edit and its source when opened.
struct FindingRow: View {
    @EnvironmentObject var model: AppModel
    let finding: Finding
    let applied: Bool
    let dismissed: Bool
    @State private var open: Bool
    #if DEBUG
    nonisolated(unsafe) static var expandFirst = false
    #else
    static let expandFirst = false
    #endif
    init(finding: Finding, applied: Bool, dismissed: Bool, open: Bool = false) {
        self.finding = finding; self.applied = applied; self.dismissed = dismissed; _open = State(initialValue: open)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(AppModel.motion) { open.toggle() } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if finding.kind == .problem { Circle().fill(Color.waste).frame(width: 7, height: 7).accessibilityLabel("问题") }
                            Text(finding.title).foregroundStyle(applied || dismissed ? .secondary : .primary)
                        }
                        Text(where_).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: 8)
                    if applied { Label("已修改", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 12) {
                    Text(finding.detail).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if !applied, finding.edit != nil || !finding.quote.isEmpty { DiffPreview(quote: finding.quote, edit: finding.edit) }
                    HStack(spacing: 8) {
                        if applied { Button("撤销修改") { model.undoFix(finding.id) } }
                        else if finding.edit != nil, !dismissed { Button("应用修改") { model.apply(finding) }.buttonStyle(.borderedProminent) }
                        Button("打开目录") { reveal(finding.path) }.help("在访达里打开它所在的文件夹，并选中它")
                        if !applied {
                            Button(dismissed ? "不再忽略" : "忽略") {
                                withAnimation(AppModel.motion) { if dismissed { model.dismissed.remove(finding.id) } else { model.dismissed.insert(finding.id) } }
                            }
                        }
                        Spacer()
                        Link("指南", destination: URL(string: finding.source)!).font(.callout)
                    }
                    if finding.edit != nil, !applied, !dismissed {
                        Text("改之前会备份原文件，随时可以撤销。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 24).padding(.bottom, 16)
                .transition(.opacity)
            }
        }
    }

    private var where_: String {
        short(finding.path) + (finding.line.map { " · 第 \($0) 行" } ?? "") + (finding.by.map { " · \($0) 的意见" } ?? "")
    }
}

/// Evidence and the change in one place: lines from the file as they are, with what would be removed and added.
/// The gutter mark carries the meaning; the tint only backs it up.
struct DiffPreview: View {
    let quote: [String]
    let edit: Finding.Edit?

    private enum Kind { case context, removed, added, note }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in line(r.0, r.1) }
        }
        .font(.callout.monospaced()).textSelection(.enabled)
        .background(.quinary.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }

    private var rows: [(String, Kind)] {
        guard let edit else { return quote.map { ($0, .context) } }
        let old = lines(edit.old), new = lines(edit.new)
        let change: [(String, Kind)] = old.map { ($0, .removed) } + new.map { ($0, .added) }
        let trimmed = Set(old.map { $0.trimmingCharacters(in: .whitespaces) })
        var out: [(String, Kind)] = [], placed = false
        for q in quote {
            if trimmed.contains(q.trimmingCharacters(in: .whitespaces)) {
                if !placed { out += change; placed = true }
            } else { out.append((q, .context)) }
        }
        if !placed {
            if edit.old.isEmpty { out.append(("文件末尾", .note)) }
            out += change
        }
        return out
    }

    private func lines(_ s: String) -> [String] {
        s.isEmpty ? [] : s.components(separatedBy: "\n").reversed().drop { $0.isEmpty }.reversed()
    }

    /// A symbol in the gutter, so a removed "- item" never reads as a double dash.
    private func line(_ text: String, _ kind: Kind) -> some View {
        let mark: String? = kind == .removed ? "minus" : kind == .added ? "plus" : nil
        let tint: Color = kind == .removed ? .red : kind == .added ? .green : .clear
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            // Its own coloured column, apart from the text, so it never reads as part of a "- item".
            Image(systemName: mark ?? "minus").font(.caption2.weight(.bold)).foregroundStyle(kind == .removed ? Color.red : Color.green).frame(width: 20)
                .opacity(mark == nil ? 0 : 1).accessibilityLabel(kind == .removed ? "删除" : kind == .added ? "新增" : "")
            Text(text.isEmpty ? " " : text).foregroundStyle(kind == .context ? .secondary : kind == .note ? .tertiary : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.leading, 4).padding(.trailing, 10).padding(.vertical, 3)
        .background(tint.opacity(0.10))
    }
}
