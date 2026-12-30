import AppKit
import SwiftUI

struct SourceApp: Identifiable, Equatable {
    let id: String
    let name: String
    let url: URL?
    private let terms: String
    private static let names = [
        AppID.boss: "BOSS 直聘", AppID.codex: "Codex", AppID.finder: "访达", AppID.calendar: "日历",
        AppID.mail: "邮件", "com.apple.Notes": "备忘录", "com.apple.MobileSMS": "信息",
        "com.apple.reminders": "提醒事项", "com.apple.Safari": "Safari 浏览器",
        "com.apple.TextEdit": "文本编辑", "com.apple.Preview": "预览", "com.apple.calculator": "计算器",
        "com.apple.Music": "音乐", "com.apple.Photos": "照片", "com.apple.Terminal": "终端",
    ]
    static let suggested = [
        AppID.finder, AppID.calendar, AppID.mail, AppID.codex, AppID.boss, "com.apple.Notes",
    ]
    init(_ id: String, at url: URL? = nil) {
        self.id = id
        self.url = url
        let file = url?.deletingPathExtension().lastPathComponent ?? ""
        var localized = (try? url?.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? file
        if localized.lowercased().hasSuffix(".app") { localized.removeLast(4) }
        if localized.hasHiddenControl || localized.contains("\n") { localized = "" }
        let fallback = id.split(separator: ".").last.map(String.init) ?? id
        name = Self.names[id] ?? (localized.isEmpty ? fallback : localized)
        terms = [id, name, file, localized, id == AppID.codex ? "ChatGPT Friday" : ""].joined(separator: " ")
    }
    func matches(_ term: String) -> Bool {
        term.clean.isEmpty || terms.localizedCaseInsensitiveContains(term.clean)
    }
    static func at(_ url: URL) -> SourceApp? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
            let id = Bundle(url: url)?.bundleIdentifier, id.validBundle, id != hubBundleID,
            id != "app.maceventhub.uiaudit"
        else { return nil }
        return SourceApp(id, at: url)
    }
    // No recursive Spotlight scan or launches. Enumeration runs only for the add sheet.
    static func discover(in directories: [URL]) -> [SourceApp] {
        var found = [String: SourceApp]()
        for directory in directories {
            let list =
                (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])) ?? []
            for url in list where url.pathExtension.lowercased() == "app" {
                guard let app = at(url), found[app.id] == nil else { continue }
                found[app.id] = app
            }
        }
        return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static var locations: [URL] {
        ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0) }
            + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    }
}

@MainActor final class AppCatalog {
    static let shared = AppCatalog()
    private var records = [String: SourceApp]()
    private let icons = NSCache<NSString, NSImage>()
    func get(_ id: String) -> SourceApp {
        if let app = records[id] { return app }
        let app = SourceApp(id, at: NSWorkspace.shared.urlForApplication(withBundleIdentifier: id))
        if app.url != nil { records[id] = app }
        return app
    }
    func remember(_ app: SourceApp) {
        if records[app.id]?.url != app.url { icons.removeObject(forKey: app.id as NSString) }
        records[app.id] = app
    }
    func icon(_ app: SourceApp) -> NSImage? {
        guard let url = app.url else { return nil }
        if let image = icons.object(forKey: app.id as NSString) { return image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: 80, height: 80)
        icons.setObject(image, forKey: app.id as NSString)
        return image
    }
}

struct AppGlyph: View {
    let app: SourceApp
    var size: CGFloat = 43
    var body: some View {
        Group {
            if let icon = AppCatalog.shared.icon(app) {
                Image(nsImage: icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                Glyph(
                    name: app.id == AppID.codex ? "terminal" : app.id == AppID.boss ? "briefcase" : "app",
                    color: Ink.muted, size: size * 0.86)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
