import AppKit
import PoopCore
import ServiceManagement
import SwiftUI
import UserNotifications

@main
struct PoopDetectorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuPanel().environmentObject(model)
        } label: {
            MenuLabel().environmentObject(model)
        }
        .menuBarExtraStyle(.window)

        Window("拉屎检测器", id: "main") {
            MainView().environmentObject(model)
        }
        .defaultSize(width: 1100, height: 720)
        .defaultLaunchBehavior(.suppressed)

        Settings { SettingsView().environmentObject(model) }
    }
}

/// Lives from launch, so notifications can open the window before the menu was ever clicked.
struct MenuLabel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        // Quiet template mark while clean; the real thing only when there is something to clean up.
        Group {
            if case .failed = model.phase { Image(systemName: "exclamationmark.triangle").accessibilityLabel("拉屎检测器没能启动") }
            else if !model.ready { Image(nsImage: PoopMark.menuIcon).accessibilityLabel("拉屎检测器，正在启动") }
            else if model.pendingGroups.isEmpty { Image(nsImage: PoopMark.menuIcon).accessibilityLabel("拉屎检测器，没有待处理的改动") }
            else { Text("💩 \(model.pendingGroups.count)").accessibilityLabel("\(model.pendingGroups.count) 个来源改了配置") }
        }
            .task {
                model.showWindow = { openWindow(id: "main") }
                if ProcessInfo.processInfo.environment["POOP_OPEN"] != nil { model.openWindow() }
                #if DEBUG
                if let path = ProcessInfo.processInfo.environment["POOP_ICON"] { writeIcon(to: path); return }
                if let dir = ProcessInfo.processInfo.environment["POOP_SHOTS"] { await takeDebugShots(to: dir) }
                #endif
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([UNNotificationCategory(
            identifier: "poop",
            actions: [UNNotificationAction(identifier: "revert", title: "撤回"),
                      UNNotificationAction(identifier: "keep", title: "保留")],
            intentIdentifiers: [])])
        if ProcessInfo.processInfo.environment["POOP_HOME"] == nil { center.requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        Task { @MainActor in AppModel.shared.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { false }

    func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let ids = (response.notification.request.content.userInfo["ids"] as? [String] ?? []).compactMap(UUID.init)
        let action = response.actionIdentifier
        await MainActor.run {
            switch action {
            case "revert": AppModel.shared.revert(ids, who: "刚才")
            case "keep": AppModel.shared.keep(ids)
            default: AppModel.shared.show(ids.first)
            }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    /// One curve for every state change; none at all with Reduce Motion, where things simply appear.
    static var motion: Animation? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .smooth(duration: 0.3) }

    @Published var snap = Snapshot()
    @Published var inventory: [InventoryGroup] = []
    @Published var locks: [(path: String, locked: Bool)] = []
    /// Shown in the main window; settingsError belongs to the Settings window, where those buttons are.
    @Published var error: String?
    @Published var settingsError: String?
    @Published var settingsTab: SettingsView.Tab?
    @Published var helperBusy = false
    enum Phase: Equatable { case starting, ready, failed(String) }
    @Published var phase = Phase.starting
    var ready: Bool { phase == .ready }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var report: DoctorReport?
    @Published var advice: Advice?
    @Published var scanning: String?
    @Published var asking: AgentKind?
    private(set) var engine: Engine?
    private var doctor: Doctor?
    var doctorRef: Doctor? { doctor }
    private var adviceFile = ""
    var showWindow: (() -> Void)?

    /// Any incident of the selected story: a group's own id changes when newer writes join it.
    @Published var selected: UUID?
    /// Counts requests to show the feed, so asking for the same story twice still works.
    @Published private(set) var jump = 0
    private(set) var jumpTo = MainView.Page.feed
    func show(_ id: UUID?) { selected = id; jumpTo = .feed; jump += 1; openWindow() }
    func open(_ p: MainView.Page) { jumpTo = p; jump += 1; openWindow() }

    struct Undo { var ids: [UUID]; var who: String; var kept = false; var at = Date() }
    @Published private var lastAction: Undo?
    /// The last 撤回 or 保留, while it still stands and is fresh.
    var undoable: Undo? {
        guard var u = lastAction, Date().timeIntervalSince(u.at) < 600 else { return nil }
        u.ids = snap.incidents.filter { u.ids.contains($0.id) && (u.kept ? $0.status == .kept : $0.status.isReverted) }.map(\.id)
        return u.ids.isEmpty ? nil : u
    }
    func undo(_ u: Undo) {
        if u.kept { let e = engine; Task.detached { e?.unkeep(u.ids) } } else { restore(u.ids) }
        lastAction = nil
    }

    // 体检
    enum Preset { case dead, remove }
    /// A page to open with a filter already set, consumed by that page.
    @Published var preset: Preset?
    @Published var presetAgent: AgentKind?
    @Published var findings: [Finding] = []
    @Published var fixes: [Engine.FixRecord] = []
    @Published var checking: String?
    @Published var deepPlan: Review.Plan?
    @Published var checkups: [Checkup] = []
    @Published var dismissed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "dismissed") ?? []) {
        didSet { UserDefaults.standard.set(Array(dismissed), forKey: "dismissed") }
    }
    var checkupFile = ""
    // 清理
    @Published var removing: RemovalRequest?
    @Published var lastRemoval: Engine.RemovalRecord?
    var removedUnits: [UUID: [String]] = [:]
    // 来源：quick checks per skill folder, and the slow session search once asked for
    var provenances: [String: Provenance] = [:]
    var creators: [String: CreatedBy?] = [:]
    var groups: [IncidentGroup] { IncidentGroup.make(snap.incidents) }
    var pendingGroups: [IncidentGroup] { groups.filter { $0.status == .pending } }

    func start() {
        guard engine == nil else { return }
        phase = .starting
        // POOP_HOME points the whole app at a sandbox directory, for testing.
        let env = ProcessInfo.processInfo.environment
        let home = env["POOP_HOME"] ?? NSHomeDirectory()
        let store = env["POOP_HOME"].map { $0 + "/Library/PoopDetector" } ?? home + "/Library/Application Support/PoopDetector"
        do {
            // A sandbox home stays a sandbox: the machine-wide launch folders are not part of it.
            let e = try Engine(home: home, storeDir: store, helperDir: env["POOP_HELPER_DIR"] ?? HelperPaths.dir,
                               systemDirs: env["POOP_HOME"] != nil ? [] : nil)
            e.onUpdate = { s in Task { @MainActor in withAnimation(AppModel.motion) { AppModel.shared.snap = s } } }
            e.onPoop = { list in Self.notify(list) }
            engine = e
            doctor = Doctor(home: home, cachePath: store + "/usage-cache.json")
            adviceFile = store + "/advice.json"
            checkupFile = store + "/checkups.json"
            checkups = FileManager.default.contents(atPath: checkupFile).flatMap { try? JSONDecoder().decode([Checkup].self, from: $0) } ?? []
            fixes = e.fixes()
            // The last check's findings, so a relaunch never reads as "clean" just because nothing was checked yet.
            findings = FileManager.default.contents(atPath: store + "/findings.json").flatMap { try? JSONDecoder().decode([Finding].self, from: $0) } ?? []
            advice = FileManager.default.contents(atPath: adviceFile).flatMap { try? JSONDecoder().decode(Advice.self, from: $0) }
            error = e.warning
            Task.detached {
                e.start()
                await MainActor.run { self.phase = .ready; self.reload() }
            }
        } catch { phase = .failed(error.localizedDescription); return }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in Task { @MainActor in AppModel.shared.engine?.refreshStatus() } }
    }

    nonisolated static func notify(_ list: [Incident]) {
        let auto = list.allSatisfy { $0.status == .autoReverted }
        let groups = IncidentGroup.make(list)
        let who = groups.map(\.who).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let content = UNMutableNotificationContent()
        content.title = auto ? "已自动撤回 \(who.joined(separator: "、")) 的改动" : "\(who.prefix(2).joined(separator: "、"))\(who.count > 2 ? " 等" : "") 改了 Agent 配置"
        content.body = groups.prefix(3).map(\.headline).joined(separator: "\n") + (groups.count > 3 ? "\n另有 \(groups.count - 3) 条，点开查看" : "")
        content.sound = .default
        // The buttons act on everything in the notification, so they only appear when all of it is shown.
        if !auto, groups.count <= 3 { content.categoryIdentifier = "poop" }
        content.userInfo = ["ids": list.filter { $0.status == .pending }.map(\.id.uuidString)]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func reload() {
        guard let e = engine, ready else { return }
        Task.detached {
            let inv = e.inventory(), locks = e.lockable()
            await MainActor.run { self.inventory = inv; self.locks = locks }
        }
    }

    func diagnose() {
        guard let doctor, scanning == nil else { return }
        scanning = "正在读取历史会话…"
        Task.detached(priority: .utility) {
            let r = doctor.run { done, total in
                if done % 50 == 0 { Task { @MainActor in if self.scanning != nil { self.scanning = "正在读取历史会话 \(done)/\(total)" } } }
            }
            await MainActor.run { self.provenances = [:]; self.report = r; self.scanning = nil }
        }
    }

    func ask(_ agent: AgentKind) {
        guard let report, asking == nil else { return }
        asking = agent
        let file = adviceFile
        Task.detached {
            let result = Result { try Advisor.ask(agent, about: report) }
            await MainActor.run {
                self.asking = nil
                switch result {
                case .success(let a):
                    self.advice = a
                    if let d = try? JSONEncoder().encode(a) {
                        FileManager.default.createFile(atPath: file, contents: d, attributes: [.posixPermissions: 0o600])
                    }
                case .failure(let e): self.error = e.localizedDescription
                }
            }
        }
    }

    func advice(for u: ContextUnit) -> Advice.Item? { advice?.items.first { $0.id == u.id } }
    /// The agent's opinion where there is one, otherwise the plain rule.
    func verdict(_ u: ContextUnit) -> ContextUnit.Verdict { advice(for: u)?.verdict ?? u.verdict }

    func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }

    func revert(_ ids: [UUID], who: String, failed: String = "没能撤回") {
        guard let e = engine else { return }
        Task.detached {
            let out = e.revert(ids)
            await MainActor.run {
                if !out.done.isEmpty { self.lastAction = Undo(ids: out.done, who: who) }
                self.finish(out, failed)
            }
        }
    }
    func restore(_ ids: [UUID]) {
        guard let e = engine else { return }
        Task.detached { let out = e.restore(ids); await MainActor.run { self.finish(out, "没能撤销") } }
    }
    private func finish(_ out: Engine.Outcome, _ title: String) {
        if !out.errors.isEmpty { error = title + "\n" + out.errors.joined(separator: "\n"); openWindow() }
        reload()
    }
    func keep(_ ids: [UUID], who: String = "") {
        let e = engine
        lastAction = Undo(ids: ids, who: who, kept: true)
        Task.detached { e?.keep(ids) }
    }

    func setRule(_ c: Culprit, _ action: ActorRule.Action, for ids: [UUID]) {
        guard let e = engine else { return }
        Task.detached {
            e.setRule(ActorRule(key: c.key, label: c.label, action: action))
            await MainActor.run {
                if action == .trust { self.keep(ids) }
                else { self.revert(ids, who: c.label, failed: "已拉黑「\(c.label)」，但这次的改动没能撤回") }
            }
        }
    }

    func setLock(_ path: String, _ on: Bool) {
        do { try engine?.setLock(path, on) } catch { self.settingsError = "锁定失败：\(error.localizedDescription)" }
        reload()
    }

    func openWindow() { NSApp.activate(ignoringOtherApps: true); showWindow?() }

    func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { self.settingsError = "设置开机启动失败：\(error.localizedDescription)" }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Runs the bundled script through the standard administrator prompt.
    func runHelperScript(_ verb: String) {
        guard let script = Bundle.main.path(forResource: "helper", ofType: "sh"),
              let binary = Bundle.main.path(forAuxiliaryExecutable: "poopd") else { settingsError = "App 包不完整，请重新构建"; return }
        guard !helperBusy else { return }
        helperBusy = true
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = ["/bin/bash", script, verb, binary, NSHomeDirectory(), "\(getuid())"].map(q).joined(separator: " ")
        let literal = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        Task.detached {
            let p = Process(), err = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "do shell script \"\(literal)\" with administrator privileges"]
            p.standardError = err
            p.standardOutput = FileHandle.nullDevice
            do { try p.run() } catch { await MainActor.run { self.settingsError = error.localizedDescription; self.helperBusy = false }; return }
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            let ok = p.terminationStatus == 0
            await MainActor.run {
                self.helperBusy = false
                if !ok && !message.contains("-128") { self.settingsError = "操作失败：\(message)" }
                if ok && verb == "install" { self.openFullDiskAccess() }
                self.engine?.refreshStatus()
            }
        }
    }

    func openFullDiskAccess() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: HelperPaths.binary)])
    }
}

/// "~/…" for the watched home, which is the real one unless POOP_HOME points elsewhere.
func short(_ path: String) -> String {
    if let home = ProcessInfo.processInfo.environment["POOP_HOME"], path == home || path.hasPrefix(home + "/") {
        return "~" + path.dropFirst(home.count)
    }
    return (path as NSString).abbreviatingWithTildeInPath
}
func reveal(_ path: String) {
    var p = path
    while !FileManager.default.fileExists(atPath: p), p.count > 1 { p = (p as NSString).deletingLastPathComponent }
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
}
