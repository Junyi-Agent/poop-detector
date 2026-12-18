import PoopCore
import SwiftUI

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var still
    /// The cards on screen while the panel is open. A card that was dealt with stays where it was,
    /// showing its outcome, so the next one never slides under the pointer. New arrivals wait behind a bar.
    @State private var frozen: [[UUID]]?
    /// Every pending incident when the panel opened; only what is not in here counts as new.
    @State private var seen: Set<UUID> = []

    /// Each card with the exact incidents it stood for when shown: a write that merges in later
    /// shows up as new instead of silently widening what 撤回 acts on.
    private var cards: [(group: IncidentGroup, scope: [UUID])] {
        guard let frozen else { return model.pendingGroups.prefix(3).map { ($0, $0.ids) } }
        return frozen.compactMap { ids in model.groups.first { $0.ids.contains(ids[0]) }.map { ($0, ids) } }
    }
    private var arrived: Int { model.pendingGroups.filter { g in g.ids.contains { !seen.contains($0) } }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            let icons = cards.contains { ActorIcon.shows($0.group.actor) }
            ForEach(cards, id: \.scope) { c in
                Divider().padding(.horizontal, 16)
                card(c.group, scope: c.scope, icon: icons).padding(.horizontal, 16).padding(.vertical, 12)
                    .transition(still ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
            let rest = model.pendingGroups.count - cards.filter { $0.group.status == .pending }.count - arrived
            if rest > 0 {
                Button("还有 \(rest) 个来源") { open() }.buttonStyle(.link).padding(.horizontal, 16).padding(.bottom, 10)
            }
            // Below the cards, so nothing already on screen moves when something new comes in.
            if frozen != nil, arrived > 0 {
                Button { withAnimation(still ? nil : .smooth(duration: 0.25)) { freeze() } } label: {
                    HStack { Text("又来了 \(arrived) 条"); Spacer(); Text("显示").foregroundStyle(.tint) }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.quinary, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 10)
                .transition(.opacity)
            }
            // An action taken elsewhere (a notification button) can still be taken back here.
            if let u = model.undoable, !cards.contains(where: { c in c.scope.contains(where: u.ids.contains) }) {
                Divider().padding(.horizontal, 16)
                HStack { Text("\(u.kept ? "已保留" : "已撤回") \(u.who) 的改动").foregroundStyle(.secondary); Spacer(); Button("撤销") { model.undo(u) } }
                    .controlSize(.small).padding(.horizontal, 16).padding(.vertical, 10)
            }
            Divider()
            footer.padding(.horizontal, 6).padding(.vertical, 5)
        }
        .frame(width: 360)
        .onAppear { freeze() }
        .onDisappear { frozen = nil }
    }

    private func freeze() {
        frozen = model.pendingGroups.prefix(3).map(\.ids)
        seen = Set(model.pendingGroups.flatMap(\.ids))
    }

    @ViewBuilder private var header: some View {
        if case .failed(let why) = model.phase {
            VStack(alignment: .leading, spacing: 6) {
                Label("监控没有启动", systemImage: "exclamationmark.triangle.fill").font(.system(size: 13, weight: .semibold))
                Text(why).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("重试") { model.start() }.controlSize(.small)
            }
        } else if !model.ready {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("正在记录现状…").font(.system(size: 13, weight: .semibold)) }
        } else if cards.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("没有待处理的改动").font(.system(size: 13, weight: .semibold))
                Text("正在监控 \(model.snap.targetCount) 个位置").foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.pendingGroups.isEmpty ? "都处理完了" : "\(model.pendingGroups.count) 个来源改了配置").font(.system(size: 13, weight: .semibold))
                    .contentTransition(still ? .identity : .numericText(value: Double(model.pendingGroups.count)))
                if model.snap.helper?.state != .running {
                    Text("来源是按时间推测的").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func card(_ g: IncidentGroup, scope: [UUID], icon: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { dismiss(); model.show(g.id) } label: {
                HStack(alignment: .top, spacing: 8) {
                    if icon { ActorIcon(name: g.actor, size: 20) }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(g.names).fontWeight(.semibold).lineLimit(1)
                            Spacer()
                            Text(g.time.ago).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(g.headline.keepingCounts).foregroundStyle(g.status == .pending ? .primary : .secondary)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if !g.confirmed, g.status == .pending { Certainty(group: g).font(.caption) }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(Highlight(bleed: 8)).help("查看详情")
            HStack(spacing: 8) {
                Spacer()
                switch g.status {
                case .pending:
                    // Neither is filled: with several cards a wall of red would push towards one answer.
                    Button("保留") { model.keep(scope, who: g.names) }
                    Button(role: .destructive) { model.revert(scope, who: g.names) } label: { Text("撤回").foregroundStyle(Color.waste) }
                default:
                    Label(g.status.title, systemImage: "checkmark").foregroundStyle(.secondary)
                    if g.status.isReverted { Button("撤销") { model.restore(scope) } }
                    else if g.status == .kept { Button("撤销") { model.undo(.init(ids: scope, who: g.names, kept: true)) } }
                }
            }
            .controlSize(.small)
            // A new identity per state, so the outcome cross-fades in instead of sliding.
            .id(g.status)
            .transition(.opacity)
            .animation(still ? nil : .easeOut(duration: 0.15), value: g.status)
        }
    }

    /// The ways out of the panel, laid out like a menu: one row each, all visible, nothing nested.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuRow(title: "打开主窗口", action: open)
            MenuRow(title: "体检", detail: model.checkups.last.map { $0.date.ago == "刚刚" ? "刚体检过" : "上次是" + $0.date.ago }) { dismiss(); model.open(.checkup) }
            if model.ready, model.snap.helper?.state != .running {
                MenuRow(title: "开启精确归因…", detail: "看清是谁改的") { model.settingsTab = .source; settings() }
            }
            Divider().padding(.horizontal, 10).padding(.vertical, 5)
            MenuRow(title: "设置…", keys: "⌘,", action: settings).keyboardShortcut(",", modifiers: .command)
            MenuRow(title: "退出拉屎检测器", keys: "⌘Q") { NSApp.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
        }
    }

    private func open() {
        dismiss()
        if let g = model.pendingGroups.first { model.show(g.id) } else { model.openWindow() }
    }
    private func settings() { dismiss(); NSApp.activate(ignoringOtherApps: true); openSettings() }
}

/// One menu-style row: highlights under the pointer and darkens while pressed, like a native menu item.
struct MenuRow: View {
    let title: String
    var detail: String? = nil
    var keys: String? = nil
    let action: () -> Void
    #if DEBUG
    /// Screenshots: draw this row as if the pointer were over it.
    nonisolated(unsafe) static var debugHover: String?
    #endif

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 12)
                if let detail { Text(detail).foregroundStyle(.secondary) }
                if let keys { Text(keys).foregroundStyle(.tertiary).monospaced() }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(Highlight(forced: forced))
    }

    private var forced: Bool {
        #if DEBUG
        return Self.debugHover == title
        #else
        return false
        #endif
    }
}

/// The panel's one hover language: a soft rounded fill under the pointer, a darker one while pressed.
/// `bleed` lets the fill reach past content that is already inset, so the text does not move.
struct Highlight: ButtonStyle {
    var forced = false
    var bleed: CGFloat = 0
    func makeBody(configuration: Configuration) -> some View { Lit(configuration: configuration, forced: forced, bleed: bleed) }

    private struct Lit: View {
        let configuration: Configuration
        let forced: Bool
        let bleed: CGFloat
        @State private var hover = false
        var body: some View {
            configuration.label
                .padding(bleed)
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : hover || forced ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(-bleed)
                .onHover { hover = $0 }
        }
    }
}
