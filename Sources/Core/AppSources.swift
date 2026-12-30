import Foundation

// App identity is the bundle ID. A label, icon or a user-supplied event title never selects an app.
enum AppID {
    static let boss = "com.hpbr.bosszhipin"
    static let codex = "com.openai.codex"
    static let finder = "com.apple.finder"
    static let calendar = "com.apple.iCal"
    static let mail = "com.apple.mail"

    static func source(_ kind: Kind, detail: String = "") -> String? {
        switch kind {
        case .app, .notification: return detail.validBundle ? detail : nil
        case .boss: return boss
        case .codex, .friday: return codex
        case .file: return finder
        case .calendar: return calendar
        default: return nil
        }
    }
}

enum AppMoment: String, Codable, CaseIterable, Identifiable {
    case launch, quit
    var id: Self { self }
    var label: String { self == .launch ? "打开" : "退出" }
    var prefix: String { label + " · " }
}

extension Entry {
    var appID: String? {
        if parent != nil && (kind == .app || kind == .notification) { return originalAppID }
        return AppID.source(kind, detail: detail)
    }
}

extension Rule {
    var validScope: Bool {
        (sourceApp == nil || ((kind == .app || kind == .notification) && sourceApp?.validBundle == true))
            && (moment == nil || kind == .app)
    }
    var appID: String? { sourceApp ?? AppID.source(kind) }
    func applies(to id: String) -> Bool {
        if let appID { return appID == id }
        return kind == .app || kind == .notification
    }
}

extension Settings {
    // v0.1 saved a single switch for both legacy services, and both moments of every selected app.
    // Optional overrides preserve the old defaults without a migration or a write at launch.
    var syncBoss: Bool { bossMirror ?? observeLegacy }
    var syncFriday: Bool { fridayMirror ?? observeLegacy }
    var readLegacy: Bool { syncBoss || syncFriday }
    func isPaused(_ id: String) -> Bool { pausedApps?.contains(id) == true }
    func isActive(_ id: String) -> Bool { !paused && !isPaused(id) }
    func captures(_ moment: AppMoment, for id: String) -> Bool {
        apps.contains(id) && (singleMoment?[id] == nil || singleMoment?[id] == moment)
    }
    func changesActivity(from previous: Settings, for rule: Rule) -> Bool {
        let ids = rule.sourceApp.map { [$0] } ?? Array(Set(previous.apps + apps))
        let moments = rule.moment.map { [$0] } ?? AppMoment.allCases
        return ids.contains { id in
            moments.contains { captures($0, for: id) != previous.captures($0, for: id) }
        }
    }

    var validSelection: Bool {
        let pinned = pinnedApps ?? []
        let paused = pausedApps ?? []
        let overrides = singleMoment ?? [:]
        return pinned.count <= 80 && paused.count <= 80 && apps.count <= 30 && notices.count <= 30
            && (pinned + paused + apps + notices).allSatisfy { $0.validBundle && $0 != hubBundleID }
            && Set(overrides.keys).isSubset(of: Set(apps))
            && Set(notices + (standaloneBoss ? [AppID.boss] : [])).count <= 30
    }
    func appSources(boss: Bool, friday: Bool, ownHook: Bool) -> [String] {
        var ids = [String]()
        if standaloneBoss || (syncBoss && (boss || bossMirror == true))
            || pinnedApps?.contains(AppID.boss) == true
        {
            ids.append(AppID.boss)
        }
        if ownHook || (syncFriday && (friday || fridayMirror == true))
            || pinnedApps?.contains(AppID.codex) == true
        {
            ids.append(AppID.codex)
        }
        ids += pinnedApps ?? []
        if !folder.isEmpty { ids.append(AppID.finder) }
        if calendar { ids.append(AppID.calendar) }
        var seen = Set<String>()
        return (ids + apps + notices).filter { $0.validBundle && $0 != hubBundleID && seen.insert($0).inserted }
    }
    mutating func keepApp(_ id: String) {
        if pinnedApps?.contains(id) != true { pinnedApps = (pinnedApps ?? []) + [id] }
    }
    mutating func setPaused(_ paused: Bool, for id: String) {
        keepApp(id)
        pausedApps?.removeAll { $0 == id }
        if paused { pausedApps = (pausedApps ?? []) + [id] }
    }
    mutating func setMoment(_ moment: AppMoment, for id: String, enabled: Bool) {
        keepApp(id)
        let other: AppMoment = moment == .launch ? .quit : .launch
        let preserve = captures(other, for: id)
        if !preserve && !enabled {
            apps.removeAll { $0 == id }
        } else if !apps.contains(id) {
            apps.append(id)
        }
        var selections = singleMoment ?? [:]
        selections[id] = preserve == enabled ? nil : (enabled ? moment : other)
        singleMoment = selections.isEmpty ? nil : selections
    }
    mutating func setNotices(_ enabled: Bool, for id: String) {
        keepApp(id)
        if enabled {
            if !notices.contains(id) { notices.append(id) }
        } else {
            notices.removeAll { $0 == id }
        }
    }
    mutating func removeApp(_ id: String) {
        pinnedApps?.removeAll { $0 == id }
        pausedApps?.removeAll { $0 == id }
        singleMoment?[id] = nil
        apps.removeAll { $0 == id }
        notices.removeAll { $0 == id }
        switch id {
        case AppID.boss:
            standaloneBoss = false
            bossMirror = false
        case AppID.codex: fridayMirror = false
        case AppID.finder: folder = ""
        case AppID.calendar:
            calendar = false
            calendarTitle = false
        default: break
        }
        // Rules and history survive removal. A later add must not silently restore an app-specific rule.
        for i in rules.indices where rules[i].appID == id {
            rules[i].enabled = false
            rules[i].ask = true
            rules[i].automaticProfile = nil
        }
    }

    var activeInputs: Settings {
        var copy = self
        copy.apps.removeAll { isPaused($0) }
        copy.notices.removeAll { isPaused($0) }
        if isPaused(AppID.boss) { copy.standaloneBoss = false }
        if isPaused(AppID.calendar) { copy.calendar = false }
        if isPaused(AppID.finder) { copy.folder = "" }
        return copy
    }
}
