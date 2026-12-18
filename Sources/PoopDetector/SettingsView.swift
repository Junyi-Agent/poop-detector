import PoopCore
import SwiftUI

struct SettingsView: View {
    enum Tab: String, CaseIterable {
        case general = "通用", source = "精确归因", rules = "来源规则", locks = "锁定"
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .source: "scope"
            case .rules: "checklist"
            case .locks: "lock"
            }
        }
    }
    @EnvironmentObject var model: AppModel
    @State private var tab: Tab
    init(tab: Tab = .general) { _tab = State(initialValue: tab) }

    var body: some View {
        TabView(selection: $tab) {
            ForEach(Tab.allCases, id: \.self) { t in
                SettingsPane(tab: t).tabItem { Label(t.rawValue, systemImage: t.symbol) }.tag(t)
            }
        }
        .onAppear { model.reload(); follow() }
        .onChange(of: model.settingsTab) { follow() }
        .failureAlert($model.settingsError)
    }

    private func follow() { if let t = model.settingsTab { tab = t; model.settingsTab = nil } }
}

/// One tab. Its height follows its content, so a short tab never sits in a tall empty window.
struct SettingsPane: View {
    @EnvironmentObject var model: AppModel
    let tab: SettingsView.Tab
    @State private var clearing = false

    var body: some View {
        Group {
            switch tab {
            case .general: general
            case .source: source
            case .rules: rules
            case .locks: locks
            }
        }
        .formStyle(.grouped).scrollDisabled(true)
        .frame(width: 540).fixedSize(horizontal: false, vertical: true)
    }

    private var general: some View {
        Form {
            Toggle("登录时启动", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            LabeledContent("历史记录") { Button("清空处理过的…") { clearing = true } }
        }
            .confirmationDialog("清空处理过的记录？", isPresented: $clearing) {
                Button("清空", role: .destructive) { model.engine?.clearHistory() }
            } message: { Text("用来撤销的备份会一起删除，已经撤回的改动之后不能再撤销。") }
    }

    private var source: some View {
        Form {
            Section {
                LabeledContent("状态") { Label { Text(status.0) } icon: { Image(systemName: status.1).foregroundStyle(status.2) } }
                if let d = model.snap.helper?.dropped, d > 0 { LabeledContent("系统丢弃的事件", value: d.formatted()) }
                // Offer the next step for the current state; everything else waits in the menu.
                LabeledContent("助手") {
                  HStack {
                    if model.helperBusy { ProgressView().controlSize(.small) }
                    switch model.snap.helper?.state {
                    case nil: Button("安装助手…") { model.runHelperScript("install") }
                    case .noFullDiskAccess: Button("打开完全磁盘访问设置") { model.openFullDiskAccess() }; manage
                    case .failed: Button("重新安装…") { model.runHelperScript("install") }; manage
                    case .running: manage
                    }
                  }
                }.disabled(model.helperBusy)
            } footer: {
                switch model.snap.helper?.state {
                case nil: note("装上后能看到是哪个进程写的，也才能信任或拉黑来源。macOS 只让 root 查看这些信息，所以需要一个助手；它只读系统日志，不改你的文件。")
                case .noFullDiskAccess: note("在「完全磁盘访问权限」里点 +，加入访达里选中的那个文件。")
                default: EmptyView()
                }
            }
        }
    }

    private var manage: some View {
        Menu("管理…") {
            Button("重新安装…") { model.runHelperScript("install") }
            Button("打开完全磁盘访问设置") { model.openFullDiskAccess() }
            Divider()
            Button("卸载助手…") { model.runHelperScript("uninstall") }
        }.menuStyle(.button).buttonStyle(.bordered).fixedSize()
    }

    private var rules: some View {
        let icons = model.snap.rules.contains { ActorIcon.shows($0.label) }
        return Form {
            Section {
                if model.snap.rules.isEmpty {
                    Text("还没有来源规则").foregroundStyle(.secondary)
                }
                ForEach(model.snap.rules) { r in
                    HStack(spacing: 8) {
                        if icons { ActorIcon(name: r.label, size: 20) }
                        Text(r.label).help(r.key)
                        Spacer()
                        Text(r.action == .block ? "自动撤回" : "不提醒").foregroundStyle(.secondary)
                        Button("移除") { model.engine?.removeRule(r.key) }
                    }
                }
            } footer: { note("在动态里对系统确认的来源选「以后…」，就能信任或拉黑它：信任的不再提醒，拉黑的改动会自动撤回。") }
        }
    }

    private var locks: some View {
        Form {
            Section {
                ForEach(model.locks, id: \.path) { l in
                    Toggle(isOn: Binding(get: { l.locked }, set: { model.setLock(l.path, $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((l.path as NSString).lastPathComponent)
                            Text(short((l.path as NSString).deletingLastPathComponent)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .help(l.path)
                    }
                }
            } footer: { note("锁上之后谁都写不进去，包括你自己的编辑器。要改的时候先来这里解锁。") }
        }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: (String, String, Color) {
        switch model.snap.helper?.state {
        case nil: ("未安装，来源靠内容推测", "questionmark.circle", .secondary)
        case .running: ("运行中", "checkmark.circle.fill", .green)
        case .noFullDiskAccess: ("缺少完全磁盘访问权限", "exclamationmark.triangle.fill", .doubt)
        case .failed: (model.snap.helper!.message, "exclamationmark.triangle.fill", .waste)
        }
    }
}
