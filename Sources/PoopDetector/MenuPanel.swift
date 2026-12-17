import PoopCore
import SwiftUI

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            ForEach(Array(model.pendingGroups.prefix(3))) { g in
                Divider().padding(.horizontal, 16)
                card(g).padding(.horizontal, 16).padding(.vertical, 12)
            }
            if model.pendingGroups.count > 3 {
                Button("还有 \(model.pendingGroups.count - 3) 个来源") { open() }.buttonStyle(.link).padding(.horizontal, 16).padding(.bottom, 10)
            }
            if let r = model.undoable {
                Divider().padding(.horizontal, 16)
                HStack { Text("已铲掉 \(r.who) 的改动").foregroundStyle(.secondary); Spacer(); Button("撤销") { model.restore(r.ids) } }
                    .controlSize(.small).padding(.horizontal, 16).padding(.vertical, 10)
            }
            Divider()
            footer.padding(.horizontal, 12).padding(.vertical, 8)
        }
        .frame(width: 360)
    }

    @ViewBuilder private var header: some View {
        if case .failed(let why) = model.phase {
            VStack(alignment: .leading, spacing: 6) {
                Label("监控没有启动", systemImage: "exclamationmark.triangle.fill").font(.headline)
                Text(why).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("重试") { model.start() }.controlSize(.small)
            }
        } else if !model.ready {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("正在记录现状…").font(.headline) }
        } else if model.pendingGroups.isEmpty {
            HStack(spacing: 12) {
                PoopShape().fill(.tertiary).frame(width: 30, height: 27)
                VStack(alignment: .leading, spacing: 1) {
                    Text("目前很干净").font(.headline)
                    Text("正在盯着 \(model.snap.targetCount) 个位置").foregroundStyle(.secondary)
                }
            }
        } else {
            Text("\(model.pendingGroups.count) 个来源拉了屎").font(.title3.bold())
        }
    }

    private func card(_ g: IncidentGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { dismiss(); model.show(g.id) } label: {
                HStack(alignment: .top, spacing: 10) {
                    ActorIcon(name: g.actor, confirmed: g.confirmed)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(g.names).font(.headline).lineLimit(1)
                            Spacer()
                            Text(g.time.ago).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(g.headline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if !g.confirmed { Certainty(group: g).font(.caption) }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("查看详情")
            // Neither is tinted: with several cards a wall of red buttons would push towards one answer.
            HStack {
                Spacer()
                Button("留着") { model.keep(g.ids) }
                Button("铲掉") { model.revert(g.ids, who: g.names) }
            }
            .controlSize(.small)
        }
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Button("打开") { open() }
            if model.ready, model.snap.helper?.state != .running {
                Button { model.settingsTab = .source; settings() } label: { Label("来源只能靠猜", systemImage: "questionmark.circle") }.help("开启精确归因，就能看到是哪个进程写的")
            }
            Spacer()
            Menu {
                Button("设置…") { settings() }
                Divider()
                Button("退出拉屎检测器") { NSApp.terminate(nil) }
            } label: { Image(systemName: "ellipsis").accessibilityLabel("更多") }
                .menuIndicator(.hidden).fixedSize()
        }
        .buttonStyle(.accessoryBar).menuStyle(.button)
    }

    private func open() {
        dismiss()
        if let g = model.pendingGroups.first { model.show(g.id) } else { model.openWindow() }
    }
    private func settings() { dismiss(); NSApp.activate(ignoringOtherApps: true); openSettings() }
}
