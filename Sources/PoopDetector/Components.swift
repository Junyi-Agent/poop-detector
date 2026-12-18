import AppKit
import PoopCore
import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { a in
            let h = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
        })
    }
    // The only two status colours. Checked for colour-blind separation in both appearances.
    static let waste = Color(light: 0xC2410C, dark: 0xD9441C)
    static let doubt = Color(light: 0xE0A030, dark: 0xC0922E)
}

extension PoopCore.Category {
    var symbol: String {
        switch self {
        case .hook: "bolt"
        case .mcp: "cable.connector"
        case .skill: "book.closed"
        case .plugin: "puzzlepiece.extension"
        case .prompt: "text.quote"
        case .env: "dollarsign.square"
        case .shell: "terminal"
        case .startup: "power"
        }
    }
}

/// The culprit's own icon when the app is installed. No stand-in letters or tiles: without a real icon the name leads.
/// A list where some rows have icons passes `keepColumn` so the names still line up.
struct ActorIcon: View {
    let name: String
    var size: CGFloat = 28
    var symbol: String?

    var body: some View {
        if let image = Self.icon(name) {
            Image(nsImage: image).resizable().frame(width: size, height: size).accessibilityHidden(true)
        } else if let s = symbol ?? Self.fallback(name) {
            Image(systemName: s).font(.system(size: size * 0.6)).foregroundStyle(.secondary)
                .frame(width: size, height: size).accessibilityHidden(true)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    /// Only "you, in a terminal" has a mark that says something by itself.
    static func fallback(_ name: String) -> String? { name.hasPrefix("你在终端") ? "terminal" : nil }

    /// Whether this name would show anything at all.
    @MainActor static func shows(_ name: String, symbol: String? = nil) -> Bool {
        icon(name) != nil || symbol != nil || fallback(name) != nil
    }

    @MainActor private static var cache: [String: NSImage?] = [:]

    @MainActor static func icon(_ name: String) -> NSImage? {
        if let hit = cache[name] { return hit }
        let path = ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications", "/System/Applications/Utilities"]
            .map { "\($0)/\(name).app" }.first { FileManager.default.fileExists(atPath: $0) }
        let image = path.map { NSWorkspace.shared.icon(forFile: $0) }
        cache[name] = .some(image)
        return image
    }
}

/// Uncertainty is the thing worth flagging; certainty is the quiet default.
struct Certainty: View {
    let group: IncidentGroup
    var body: some View {
        if group.confirmed { Text("系统确认").foregroundStyle(.secondary) }
        else {
            Label("推测来源", systemImage: "questionmark.circle.fill").labelStyle(.titleAndIcon)
                .symbolRenderingMode(.palette).foregroundStyle(.white, Color.doubt)
                .foregroundStyle(.secondary)
        }
    }
}

extension String {
    /// "1 个 Skill" stays on one line: no break between the number, 个 and the noun.
    var keepingCounts: String {
        replacing(#/(\d+) 个( ?)/#) { m in "\(m.1)\u{00A0}个" + (m.2.isEmpty ? "\u{2060}" : "\u{00A0}") }
    }
}

extension IncidentGroup {
    var actor: String { first.culprits.first?.label ?? "不明来源" }
    var names: String { first.culprits.isEmpty ? "不明来源" : first.culprits.map(\.label).joined(separator: "、") }
}

/// The mark: a three-tier swirl. Template in the menu bar, filled in the app icon.
enum PoopMark {
    /// Wide gaps keep the tiers apart at menu bar size; `tight` is for large sizes.
    static func path(in r: CGRect, tight: Bool) -> CGPath {
        let p = CGMutablePath()
        func x(_ v: CGFloat) -> CGFloat { r.minX + v * r.width }
        func y(_ v: CGFloat) -> CGFloat { r.minY + v * r.height }
        func tier(_ a: CGFloat, _ b: CGFloat, _ top: CGFloat, _ bottom: CGFloat) {
            let box = CGRect(x: x(a), y: y(top), width: (b - a) * r.width, height: (bottom - top) * r.height)
            p.addRoundedRect(in: box, cornerWidth: box.height / 2, cornerHeight: box.height / 2)
        }
        tier(0.04, 0.96, tight ? 0.655 : 0.69, 0.94)
        tier(0.16, 0.84, tight ? 0.38 : 0.41, 0.64)
        p.move(to: CGPoint(x: x(0.36), y: y(0.36)))
        p.addCurve(to: CGPoint(x: x(0.50), y: y(0.04)), control1: CGPoint(x: x(0.18), y: y(0.26)), control2: CGPoint(x: x(0.52), y: y(0.22)))
        p.addCurve(to: CGPoint(x: x(0.64), y: y(0.36)), control1: CGPoint(x: x(0.72), y: y(0.10)), control2: CGPoint(x: x(0.84), y: y(0.30)))
        p.closeSubpath()
        return p
    }

    @MainActor static let menuIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: true) { r in
            NSGraphicsContext.current?.cgContext.addPath(path(in: r.insetBy(dx: 0.5, dy: 0.5), tight: false))
            NSGraphicsContext.current?.cgContext.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

struct PoopShape: Shape { func path(in r: CGRect) -> Path { Path(PoopMark.path(in: r, tight: true)) } }

extension Date {
    var ago: String {
        Date().timeIntervalSince(self) < 60 ? "刚刚" : formatted(.relative(presentation: .named).locale(Locale(identifier: "zh_CN")))
    }
}

/// Stands in for a page until monitoring runs, and says so plainly when it does not.
struct StartupView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if case .failed(let why) = model.phase {
            ContentUnavailableView {
                Label("监控没有启动", systemImage: "exclamationmark.triangle")
            } description: { Text(why) } actions: { Button("重试") { model.start() } }
        } else {
            VStack(spacing: 10) { ProgressView(); Text("正在记录现状…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct SourceSettingsButton: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    var body: some View { Button("开启精确归因…") { model.settingsTab = .source; openSettings() } }
}

extension View {
    func failureAlert(_ message: Binding<String?>) -> some View {
        alert("没能完成", isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("好") {}
        } message: { Text(message.wrappedValue ?? "") }
    }
}
