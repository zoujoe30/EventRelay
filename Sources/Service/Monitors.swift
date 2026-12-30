import AppKit
import EventKit
import Foundation

enum FolderScan {
    struct Snapshot {
        var items = [String: String]()
        struct File {
            let name: String
            let key: String
        }
        func added(after old: Snapshot) -> [File] {
            items.keys.sorted().compactMap { name in
                guard let tag = items[name], old.items[name] != tag, !name.hasHiddenControl,
                    !name.contains("\n"), name.utf8.count < 400
                else { return nil }
                return File(name: name, key: tag)
            }
        }
    }
    static func scan(_ folder: URL) throws -> Snapshot {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileResourceIdentifierKey, .creationDateKey,
        ]
        let list = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        guard list.count <= 5000 else { throw Issue.message("文件夹超过 5000 项，请选择较小的目录。") }
        var result = Snapshot()
        for url in list
        where !["crdownload", "partial", "download", "part", "tmp"].contains(url.pathExtension.lowercased()) {
            guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true,
                v.isSymbolicLink == false
            else { continue }
            let inode = v.fileResourceIdentifier.map { String(describing: $0) } ?? ""
            let created = v.creationDate?.timeIntervalSince1970 ?? 0
            result.items[url.lastPathComponent] = "\(url.path)|\(inode)|\(created)".sha256
        }
        return result
    }
}

final class FolderWatcher {
    private let queue = DispatchQueue(label: "MacEventHub.Folder", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var job: DispatchWorkItem?
    private var baseline: FolderScan.Snapshot?
    private var url: URL?
    var status: ((String) -> Void)?
    var emit: ((Signal) -> Void)?
    func start(_ folder: URL) {
        queue.async { [weak self] in self?.begin(folder) }
    }
    func stop() { queue.async { [weak self] in self?.end() } }
    private func end() {
        source?.cancel()
        source = nil
        job?.cancel()
        job = nil
        baseline = nil
        url = nil
    }
    private func begin(_ folder: URL) {
        end()
        let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            status?("无法读取，请重新选择目录")
            return
        }
        url = folder
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: queue)
        src.setEventHandler { [weak self] in
            guard let self, let active = self.source, active.handle == UInt(descriptor) else { return }
            if !active.data.intersection([.delete, .rename, .revoke]).isEmpty {
                self.end()
                self.status?("目录已移动或失效，请重选")
                return
            }
            self.job?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.update() }
            self.job = item
            self.queue.asyncAfter(deadline: .now() + 0.55, execute: item)
        }
        src.setCancelHandler { close(descriptor) }
        source = src
        src.resume()
        update()
    }
    private func update() {
        guard let url else { return }
        do {
            let now = try FolderScan.scan(url)
            defer { baseline = now }
            guard let baseline else {
                status?("已监听 · 仅新文件名")
                return
            }
            let new = now.added(after: baseline)
            if new.count > 80 {
                emit?(
                    Signal(
                        kind: .file, key: "batch-" + new.map(\.key).joined().sha256,
                        title: "一次新增 \(new.count) 个文件", detail: "批量变动已合并，不包含路径或文件内容。"))
                return
            }
            for item in new {
                emit?(Signal(kind: .file, key: item.key, title: item.name, detail: "监听目录出现新文件，仅提供文件名。"))
            }
        } catch {
            baseline = nil
            status?((error as? Issue)?.localizedDescription ?? "读取失败，请重新选择文件夹")
        }
    }
    deinit {
        source?.cancel()
        job?.cancel()
    }
}

struct NoticeParser {
    static let bossActivity = "container_create_or_lookup_app_group_path_by_app_group_identifier: success"
    static let bossBadge = "[com.hpbr.bosszhipin] Setting badge number to "
    static func bossProbe(_ data: Data) -> Int32? {
        guard data.count < 131072,
            let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let path = row["processImagePath"] as? String, path.hasSuffix("/BossZP.app/BossZP"),
            let pid = (row["processID"] ?? row["processIdentifier"]) as? Int32, pid > 1,
            let message = row["eventMessage"] as? String, let format = row["formatString"] as? String
        else { return nil }
        if row["category"] as? String == "unspecified",
            row["subsystem"] as? String == "com.apple.containermanager",
            message == bossActivity, format == "%{public}s: success"
        {
            return pid
        }
        guard row["category"] as? String == "Connections",
            row["subsystem"] as? String == "com.apple.UserNotifications",
            format == "[%{public}@] Setting badge number to %{public}@", message.hasPrefix(bossBadge),
            let value = Int(message.dropFirst(bossBadge.count)), (0...999999).contains(value),
            message == bossBadge + String(value)
        else { return nil }
        return pid
    }

    static func predicate(_ bundleIDs: [String], probeBoss: Bool = false) -> String? {
        guard (1...(probeBoss ? 31 : 30)).contains(bundleIDs.count), bundleIDs.allSatisfy(\.validBundle) else {
            return nil
        }
        let filters = bundleIDs.map {
            #"eventMessage BEGINSWITH "Delivering <NotificationRecord app:\"\#($0)\" ""#
        }
        let ordinary =
            #"process == "usernoted" AND category == "application" AND ("#
            + filters.joined(separator: " OR ") + ")"
        guard probeBoss, bundleIDs.contains(AppID.boss) else { return ordinary }
        return "(" + ordinary + ")"
            + #" OR (processImagePath ENDSWITH "/BossZP.app/BossZP" AND ((subsystem == "com.apple.containermanager" AND eventMessage == "\#(bossActivity)") OR (subsystem == "com.apple.UserNotifications" AND category == "Connections" AND eventMessage BEGINSWITH "\#(bossBadge)")))"#
    }
    static func read(_ data: Data, allow: Set<String>) -> String? {
        guard data.count < 131072, let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            row["processImagePath"] as? String == "/usr/sbin/usernoted",
            row["category"] as? String == "application",
            (row["formatString"] as? String)?.hasPrefix("Delivering ") == true,
            let msg = row["eventMessage"] as? String
        else { return nil }
        let prefix = "Delivering <NotificationRecord app:\""
        guard msg.hasPrefix(prefix) else { return nil }
        let rest = msg.dropFirst(prefix.count)
        guard let end = rest.firstIndex(of: "\""), rest[end...].hasPrefix("\" ") else { return nil }
        let app = String(rest[..<end])
        return allow.contains(app) && app.validBundle ? app : nil
    }
}

// Uses a narrowly filtered live OS signal. No notification database or text is retained.
final class Notices {
    private var process: Process?
    var emit: ((String) -> Void)?
    var health: ((String) -> Void)?
    var bossProbe: ((Int32) -> Void)?
    func stop() {
        guard let p = process else { return }
        process = nil
        if p.isRunning { p.terminate() }
    }
    func start(_ list: [String], probeBoss: Bool = false) {
        stop()
        let allowed = Set(list)
        guard let predicate = NoticeParser.predicate(Array(allowed), probeBoss: probeBoss) else { return }
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--level", "info", "--style", "ndjson", "--predicate", predicate]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            health?("系统日志不可用")
            return
        }
        process = p
        health?("运行中 · 等待系统信号")
        let h = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                try? h.close()
                DispatchQueue.main.async { [weak self] in
                    if self?.process === p {
                        self?.process = nil
                        self?.health?("已中断，请重新启用")
                    }
                }
            }
            var line = Data()
            var skipping = false
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                for b in chunk {
                    if b == 10 {
                        if !skipping, let id = NoticeParser.read(line, allow: allowed) {
                            DispatchQueue.main.async { [weak self] in if self?.process === p { self?.emit?(id) }
                            }
                        } else if !skipping, probeBoss, let pid = NoticeParser.bossProbe(line) {
                            DispatchQueue.main.async { [weak self] in
                                if self?.process === p { self?.bossProbe?(pid) }
                            }
                        }
                        skipping = false
                        line.removeAll(keepingCapacity: true)
                    } else if line.count < 131072 {
                        line.append(b)
                    } else {
                        skipping = true
                    }
                }
            }
        }
    }
    deinit { stop() }
}

@MainActor
final class Inputs {
    private var settings = Settings()
    private var workspaceMonitor: NSKeyValueObservation?
    private var workspaceGeneration = UUID()
    private var wakeObserver: NSObjectProtocol?
    private var tracked = [pid_t: WatchedApp]()
    private var notices = Notices()
    private var folder: FolderWatcher?
    private var generation = UUID()
    private var bossBase: BossList?
    private var reading = false
    private var lastCheck = Date.distantPast
    private var lastCalendar = Date.distantPast
    private var calendarStore: EKEventStore?
    private var lastHint = [String: Date]()
    private var paused = true
    var emit: ((Signal) -> Void)?
    var status: ((Kind, String) -> Void)?
    var compatibility = Compatibility()
    var wantsLegacyBoss = false
    var bossSample: ((Bool, Bool) -> Void)?
    private var bossGeneration = UUID()
    private var bossNudge: Task<Void, Never>?
    func configure(_ new: Settings, legacyActive: Bool) {
        let appsChanged =
            settings.apps != new.apps || settings.wake != new.wake || settings.singleMoment != new.singleMoment
        let folderChanged = settings.folder != new.folder
        let noticeChanged =
            settings.notices != new.notices || settings.standaloneBoss != new.standaloneBoss
            || wantsLegacyBoss != legacyActive
        let calendarChanged = settings.calendar != new.calendar || settings.calendarTitle != new.calendarTitle
        let pauseChanged = paused != new.paused
        let first = generation == bootID
        settings = new
        wantsLegacyBoss = legacyActive
        paused = new.paused
        if new.paused {
            stop()
            return
        }
        if first || pauseChanged || appsChanged { installWorkspace() }
        if first || pauseChanged || folderChanged { installFolder() }
        if first || pauseChanged || noticeChanged { installNotices() }
        if first || pauseChanged || calendarChanged {
            lastCalendar = .distantPast
            calendarStore = nil
            calendarPulse()
        }
    }
    private let bootID = UUID()
    init() { generation = bootID }
    func stop() {
        generation = UUID()
        paused = true
        stopWorkspace()
        folder?.stop()
        folder = nil
        notices.stop()
        calendarStore = nil
        resetBoss()
    }
    private func installFolder() {
        generation = UUID()
        let gen = generation
        folder?.stop()
        folder = nil
        guard !settings.folder.isEmpty else { return }
        let f = FolderWatcher()
        f.emit = { [weak self] s in Task { @MainActor in if self?.generation == gen { self?.emit?(s) } } }
        f.status = { [weak self] msg in
            Task { @MainActor in if self?.generation == gen { self?.status?(.file, msg) } }
        }
        folder = f
        f.start(URL(fileURLWithPath: settings.folder))
    }
    private func stopWorkspace() {
        workspaceGeneration = UUID()
        workspaceMonitor?.invalidate()
        workspaceMonitor = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        tracked.removeAll()
    }
    private func installWorkspace() {
        stopWorkspace()
        let workspace = NSWorkspace.shared
        wakeObserver = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.paused else { return }
                self.resetBoss()
                self.lastCalendar = .distantPast
                if self.settings.wake {
                    self.emit?(
                        Signal(
                            kind: .wake, key: String(Int(Date().timeIntervalSince1970 / 5)),
                            title: "Mac 已从睡眠中唤醒", detail: "系统唤醒事件。"))
                }
            }
        }
        // The notification-center launch/terminate pair misses menu-bar apps. Observe the
        // workspace's actual insertion/removal deltas, never emit events for the initial snapshot.
        let allowed = Set(settings.apps)
        guard !allowed.isEmpty else { return }
        let token = workspaceGeneration
        for app in workspace.runningApplications {
            if let selected = WatchedApp(app, allowed: allowed) { tracked[app.processIdentifier] = selected }
        }
        workspaceMonitor = workspace.observe(\.runningApplications, options: [.old, .new]) {
            [weak self] _, change in
            let old = change.oldValue ?? []
            let new = change.newValue ?? []
            let remaining = Set(new.map(\.processIdentifier))
            let previous = Set(old.map(\.processIdentifier))
            let removed = old.map(\.processIdentifier).filter { !remaining.contains($0) }
            let added = new.filter { !previous.contains($0.processIdentifier) }.compactMap {
                WatchedApp($0, allowed: allowed)
            }
            Task { @MainActor [weak self] in
                guard let self, !self.paused, self.workspaceGeneration == token else { return }
                for pid in removed {
                    if let app = self.tracked.removeValue(forKey: pid) { self.record(app, .quit) }
                }
                for app in added where self.tracked[app.pid] == nil {
                    self.tracked[app.pid] = app
                    self.record(app, .launch)
                }
            }
        }
    }
    private struct WatchedApp {
        let pid: pid_t
        let id: String
        let name: String
        init?(_ app: NSRunningApplication, allowed: Set<String>) {
            guard let bundle = app.bundleIdentifier, allowed.contains(bundle) else { return nil }
            pid = app.processIdentifier
            id = bundle
            let name = app.localizedName ?? bundle
            self.name = name.hasHiddenControl || name.contains("\n") || name.utf8.count > 400 ? bundle : name
        }
    }
    private func record(_ app: WatchedApp, _ moment: AppMoment) {
        guard settings.captures(moment, for: app.id) else { return }
        emit?(
            Signal(
                kind: .app,
                key: "\(app.id)|\(app.pid)|\(moment.label)|\(Int(Date().timeIntervalSince1970))",
                title: moment.prefix + app.name, detail: app.id))
    }
    private func resetBoss() {
        bossGeneration = UUID()
        bossBase = nil
        bossNudge?.cancel()
        bossNudge = nil
        lastCheck = .distantPast
    }
    private func nudgeBoss() {
        guard !paused, settings.standaloneBoss, !wantsLegacyBoss, bossNudge == nil else { return }
        bossNudge = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            self?.bossNudge = nil
            self?.checkBoss(force: true)
        }
    }
    private func installNotices() {
        notices.stop()
        lastHint = [:]
        resetBoss()
        var ids = settings.notices
        if settings.standaloneBoss && !wantsLegacyBoss { ids.append("com.hpbr.bosszhipin") }
        notices.health = { [weak self] s in self?.status?(.notification, s) }
        notices.emit = { [weak self] id in
            guard let self, !self.paused else { return }
            let now = Date()
            if id == AppID.boss { self.nudgeBoss() }
            guard self.settings.notices.contains(id),
                now.timeIntervalSince(self.lastHint[id] ?? .distantPast) > 1
            else { return }
            self.lastHint[id] = now
            self.status?(.notification, "已捕获通知信号")
            self.emit?(
                Signal(
                    kind: .notification, key: "\(id)-\(Int(now.timeIntervalSince1970))", title: "应用收到新通知",
                    detail: id))
        }
        notices.bossProbe = { [weak self] pid in
            guard let self, self.bossBase?.pid == pid else { return }
            self.nudgeBoss()
        }
        notices.start(Array(Set(ids)), probeBoss: settings.standaloneBoss && !wantsLegacyBoss)
    }
    func pulse() {
        guard !paused else { return }
        checkBoss(force: false)
        calendarPulse()
    }
    private func checkBoss(force: Bool) {
        guard settings.standaloneBoss, !wantsLegacyBoss, !reading,
            !paused, Date().timeIntervalSince(lastCheck) > (force ? 0.3 : (bossBase == nil ? 4 : 14))
        else { return }
        lastCheck = Date()
        guard AXIsProcessTrusted() else {
            bossBase = nil
            bossSample?(false, false)
            status?(.boss, "需开启辅助功能")
            return
        }
        reading = true
        let epoch = bossGeneration
        Task {
            let rows = await Task.detached(priority: .utility) { BossReader.readList() }.value
            self.reading = false
            guard epoch == self.bossGeneration, !self.paused, self.settings.standaloneBoss,
                !self.wantsLegacyBoss
            else { return }
            self.bossSample?(rows != nil, AXIsProcessTrusted())
            guard let rows else {
                self.bossBase = nil
                self.status?(.boss, "回到消息 → 聊天 → 全部")
                return
            }
            defer { self.bossBase = rows }
            self.status?(.boss, "列表已就绪")
            guard let old = self.bossBase else { return }
            for row in rows.matches(after: old, target: nil) {
                self.emit?(
                    Signal(
                        kind: .boss, key: row.fingerprint, title: "BOSS 收到新来信",
                        detail: "未读数和消息预览出现变化。请到原会话核实，不自动回复。"))
            }
        }
    }
    private func calendarPulse() {
        guard settings.calendar, Date().timeIntervalSince(lastCalendar) > 45 else { return }
        lastCalendar = Date()
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            status?(.calendar, "日历读取权限未开启")
            return
        }
        let store = calendarStore ?? EKEventStore()
        calendarStore = store
        let now = Date()
        let pred = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(600), calendars: nil)
        status?(.calendar, "已连接 · 提前 10 分钟")
        for e in store.events(matching: pred) where !e.isAllDay && e.status != .canceled && e.startDate >= now {
            guard let uid = e.eventIdentifier else { continue }
            let t = DateFormatter.localizedString(from: e.startDate, dateStyle: .none, timeStyle: .short)
            let title =
                settings.calendarTitle
                ? String((e.title ?? "日程").prefix(80)).replacingOccurrences(of: "\n", with: " ") : "即将有日程"
            emit?(
                Signal(
                    kind: .calendar, key: "\(uid)-\(e.startDate.timeIntervalSince1970)",
                    title: title.isEmpty ? "即将有日程" : title, detail: "开始时间 \(t)。未读取与会者、地点或备注。"))
        }
    }
}
