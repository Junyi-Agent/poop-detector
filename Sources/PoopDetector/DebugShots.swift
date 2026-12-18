#if DEBUG
import AppKit
import PoopCore
import SwiftUI

/// Debug builds only: with POOP_SHOTS set, open each page in a real window off screen, capture it, quit.
/// An app may capture its own windows without the screen recording permission.
@MainActor
func takeDebugShots(to dir: String) async {
    let model = AppModel.shared
    while !model.ready || model.report == nil {
        if model.ready, model.report == nil, model.scanning == nil { model.diagnose() }
        try? await Task.sleep(for: .milliseconds(100))
    }
    let size = NSSize(width: 1100, height: 720)
    typealias Show = (AnyView, NSSize, NSWindow.StyleMask, String) -> Void
    func round(_ views: (Show) -> Void) async {
    var windows: [(NSWindow, String)] = []
    for look in [NSAppearance.Name.aqua, .darkAqua] {
        let suffix = look == .aqua ? "light" : "dark"
        func show(_ view: AnyView, _ size: NSSize, _ style: NSWindow.StyleMask, _ name: String) {
            let w = ActiveWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
            let host = NSHostingView(rootView: view.environmentObject(model).environment(\.controlActiveState, .key))
            host.sceneBridgingOptions = .all
            host.sizingOptions = []
            w.isReleasedWhenClosed = false
            if name.hasPrefix("settings-"), let tab = SettingsView.Tab.allCases.first(where: { name == "settings-\($0)" }) {
                // The Settings scene is an NSTabViewController with toolbar tabs; build the same thing so the shot matches.
                let tabs = NSTabViewController()
                tabs.tabStyle = .toolbar
                for t in SettingsView.Tab.allCases {
                    let vc = NSHostingController(rootView: SettingsPane(tab: t).environmentObject(model))
                    vc.sizingOptions = .preferredContentSize
                    let item = NSTabViewItem(viewController: vc)
                    item.label = t.rawValue
                    item.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil)
                    tabs.addTabViewItem(item)
                }
                tabs.selectedTabViewItemIndex = SettingsView.Tab.allCases.firstIndex(of: tab)!
                w.contentViewController = tabs
                w.toolbarStyle = .preference
                w.appearance = NSAppearance(named: look)
                w.setFrameOrigin(NSPoint(x: -6000, y: 200))
                w.orderFrontRegardless()
                windows.append((w, "\(dir)/\(name)-\(suffix).png"))
                return
            }
            w.contentView = host
            w.appearance = NSAppearance(named: look)
            w.setContentSize(size)
            w.setFrameOrigin(NSPoint(x: -6000, y: 200))
            w.orderFrontRegardless()
            windows.append((w, "\(dir)/\(name)-\(suffix).png"))
        }
        views(show)
    }
    // A window is done once two captures in a row match; slow ones get up to 10 s.
    var last: [String: Data] = [:]
    for _ in 0..<50 where !windows.isEmpty {
        try? await Task.sleep(for: .milliseconds(200))
        windows.removeAll { w, path in
            guard let png = capture(w) else { return false }
            defer { last[path] = png }
            guard last[path] == png else { return false }
            try? png.write(to: URL(fileURLWithPath: path))
            w.orderOut(nil)
            return true
        }
    }
    for (_, path) in windows { NSLog("capture failed: \(path)"); try? last[path]?.write(to: URL(fileURLWithPath: path)) }
    }
    let full: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    func menu(_ show: Show, _ name: String) {
        let fit = NSHostingView(rootView: MenuPanel().environmentObject(model)).fittingSize
        show(AnyView(MenuPanel().background(.regularMaterial)), fit, [.borderless], name)
    }
    model.reload()
    model.checkup(deep: nil)
    while model.checking != nil { try? await Task.sleep(for: .milliseconds(100)) }
    let demo = ProcessInfo.processInfo.environment["POOP_HOME"]?.hasSuffix("/demo") == true
    if demo, let home = ProcessInfo.processInfo.environment["POOP_HOME"] {
        // What an agent review returns, so the diff can be seen without spending tokens.
        model.findings.insert(Finding(rule: "agent-review", kind: .problem, path: home + "/.claude/CLAUDE.md", line: 4,
            title: "测试要求前后矛盾：一处要求跑全部测试，一处只跑相关测试",
            detail: "两条指令冲突时 Claude 可能任选一条。保留后一条更具体的说法，删掉前一条。",
            quote: ["- ALWAYS run the full test suite after every change", "- Run only the tests related to your change"],
            source: Lint.Doc.memory, edit: .init(old: "- ALWAYS run the full test suite after every change\n", new: ""), by: "Claude Code"), at: 0)
        FindingRow.expandFirst = true
    }
    await round { show in
        for page in MainView.Page.allCases { show(AnyView(MainView(page: page, expanded: ["atuin"])), size, full, "\(page)") }
        for tab in SettingsView.Tab.allCases { show(AnyView(EmptyView()), NSSize(width: 540, height: 320), [.titled, .closable], "settings-\(tab)") }
        menu(show, "menu")
        show(AnyView(MainView(page: .context)), NSSize(width: 860, height: 600), full, "context-narrow")
    }
    MenuRow.debugHover = "体检"
    await round { show in menu(show, "menu-hover") }
    MenuRow.debugHover = nil
    // Only in the fake home: show a file diff, then a finished revert with its undo.
    if let home = ProcessInfo.processInfo.environment["POOP_HOME"], home.hasSuffix("/demo"), model.pendingGroups.count > 1 {
        model.selected = model.pendingGroups[1].id
        await round { show in show(AnyView(MainView(page: .feed)), size, full, "feed-diff") }
        let first = model.pendingGroups[0]
        model.selected = first.id
        model.revert(first.ids, who: first.names)
        while model.undoable == nil, model.error == nil { try? await Task.sleep(for: .milliseconds(50)) }
        await round { show in show(AnyView(MainView(page: .feed)), size, full, "feed-undo"); menu(show, "menu-undo") }
    }
    // The agent's own built-ins: far bigger than the rest, drawn off the scale.
    ContextView.debugFilter = .host
    await round { show in show(AnyView(MainView(page: .context)), size, full, "context-host") }
    ContextView.debugFilter = nil
    // Cleaning: several advised rows chosen (selection only, nothing is changed).
    ContextView.debugSelect = 3
    await round { show in show(AnyView(MainView(page: .context)), size, full, "context-select") }
    ContextView.debugSelect = 0
    // 来源: one skill chosen, with the session search already done so the shot shows its answer.
    let skills = (model.report?.units ?? []).filter { $0.kind == .skill && !$0.disabled && $0.path != nil && (model.report?.sessions[$0.agent] ?? 0) > 0 }
    if let u = skills.first(where: { model.provenance($0.path!).installer == nil && model.provenance($0.path!).born != nil
                                    && ProvenanceFinder.createdBy($0.path!, born: model.provenance($0.path!).born!, home: model.home) != nil })
                ?? skills.first(where: { model.provenance($0.path!).installer != nil }) ?? skills.first {
        let p = model.provenance(u.path!)
        if p.installer == nil, let b = p.born { model.creators[u.path!] = .some(ProvenanceFinder.createdBy(u.path!, born: b, home: model.home)) }
        ContextView.debugPick = (u.agent, u.name)
        await round { show in show(AnyView(MainView(page: .context)), size, full, "context-origin") }
        ContextView.debugPick = nil
    }
    // A dry run on whatever home this is: where each advised row would be removed from. Nothing is changed.
    model.requestRemoval(units: model.removable)
    if let req = model.removing {
        model.removing = nil
        let lines = ["将处理 \(req.names.count) 项：" + req.names.joined(separator: "、"),
                     "改动位置：" + Set(req.refs.map { short($0.path) + ($0.entry.map { "/" + $0 } ?? "") }).sorted().joined(separator: "、"),
                     "跳过：" + req.skipped.joined(separator: "；")]
        try? lines.joined(separator: "\n").write(toFile: dir + "/removal-plan.txt", atomically: true, encoding: .utf8)
    }
    // Only in the fake home, never in "real", whose files are the user's own through symlinks.
    // A switched-off plugin: its state in words, and both ways forward.
    if model.inventory.contains(where: { $0.switchable && $0.off }) {
        InventoryView.selectOff = true
        await round { show in show(AnyView(MainView(page: .inventory)), size, full, "inventory-off") }
        InventoryView.selectOff = false
    }
    if demo {
        model.reload()
        try? await Task.sleep(for: .milliseconds(300))
        InventoryView.selectDead = true
        model.preset = .dead
        await round { show in show(AnyView(MainView(page: .inventory)), size, full, "inventory-clean") }
        let dead = model.inventory.filter { !$0.dead.isEmpty }
        model.requestRemoval(groups: dead)
        if let req = model.removing { model.removing = nil; model.perform(req) }
        try? await Task.sleep(for: .milliseconds(300))
        InventoryView.selectDead = false
        await round { show in show(AnyView(MainView(page: .inventory, expanded: Set(dead.compactMap(\.source)))), size, full, "inventory-removed") }
    }
    NSApp.terminate(nil)
}

/// With POOP_ICON set, writes the 1024 px app icon and quits. Only run when the mark changes.
@MainActor
func writeIcon(to path: String) {
    let view = ZStack {
        RoundedRectangle(cornerRadius: 186, style: .continuous)
            .fill(LinearGradient(colors: [Color(light: 0xFFE7C2, dark: 0xFFE7C2), Color(light: 0xF3A75A, dark: 0xF3A75A)], startPoint: .top, endPoint: .bottom))
            .frame(width: 824, height: 824).shadow(color: .black.opacity(0.28), radius: 14, y: 10)
        PoopShape().fill(LinearGradient(colors: [Color(light: 0x8A4B22, dark: 0x8A4B22), Color(light: 0x5A2C12, dark: 0x5A2C12)], startPoint: .top, endPoint: .bottom))
            .frame(width: 540, height: 490).offset(y: -14)
        HStack(spacing: 96) { ForEach(0..<2, id: \.self) { _ in Circle().fill(.white).frame(width: 66).overlay(Circle().fill(.black).frame(width: 30).offset(x: 10)) } }
            .offset(y: 2)
    }.frame(width: 1024, height: 1024)
    let r = ImageRenderer(content: view)
    if let image = r.cgImage { try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
    NSApp.terminate(nil)
}

/// Draws as the active window without taking focus from whatever the user is doing.
private final class ActiveWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override func constrainFrameRect(_ r: NSRect, to _: NSScreen?) -> NSRect { r }
}

@MainActor
private func capture(_ w: NSWindow) -> Data? {
    typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
          let image = unsafeBitCast(sym, to: Fn.self)(.null, 1 << 3, UInt32(w.windowNumber), 1 << 0)?.takeRetainedValue() else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}
#endif
