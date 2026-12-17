#if DEBUG
import AppKit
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
    await round { show in
        for page in MainView.Page.allCases { show(AnyView(MainView(page: page, expanded: ["atuin"])), size, full, "\(page)") }
        for tab in SettingsView.Tab.allCases { show(AnyView(SettingsView(tab: tab)), NSSize(width: 540, height: 320), [.titled, .closable], "settings-\(tab)") }
        menu(show, "menu")
        show(AnyView(MainView(page: .context)), NSSize(width: 860, height: 600), full, "context-narrow")
    }
    // Only in the fake home: show a file diff, then a finished revert with its undo.
    if let home = ProcessInfo.processInfo.environment["POOP_HOME"], home.hasSuffix("/demo"), model.pendingGroups.count > 1 {
        model.selected = model.pendingGroups[1].id
        await round { show in show(AnyView(MainView()), size, full, "feed-diff") }
        let first = model.pendingGroups[0]
        model.selected = first.id
        model.revert(first.ids, who: first.names)
        while model.undoable == nil, model.error == nil { try? await Task.sleep(for: .milliseconds(50)) }
        await round { show in show(AnyView(MainView()), size, full, "feed-undo"); menu(show, "menu-undo") }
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
