import AppKit
import EventKit
import ServiceManagement
import SwiftUI
import UserNotifications

enum Page: String, CaseIterable, Identifiable {
    case home, app, events, approvals, rules, connections, settings, advanced
    var id: Self { self }
    var label: String {
        switch self {
        case .home: return "事件来源"
        case .app: return "App 详情"
        case .events: return "历史记录"
        case .approvals: return "审批记录"
        case .rules: return "处理规则"
        case .connections: return "Agent 与通知"
        case .settings: return "设置"
        case .advanced: return "数据与诊断"
        }
    }
}
enum Panel: Identifiable {
    case plan(AppPlan)
    case entry(UUID)
    case follow(Entry)
    case rule(Rule)
    case templates, addApp
    case credentials(Destination)
    case receiver, info
    var id: String {
        switch self {
        case .plan(let proposal): return "plan" + proposal.app
        case .follow(let e): return "follow" + e.id.uuidString
        case .entry(let id): return "event" + id.uuidString
        case .rule(let r): return "rule" + r.id.uuidString
        case .templates: return "templates"
        case .addApp: return "addApp"
        case .credentials(let target): return target.rawValue
        case .receiver: return "receive"
        case .info: return "info"
        }
    }
}

@MainActor final class Hub: ObservableObject {
    let journal: Journal
    let legacy: Compatibility
    let installer: HookInstaller
    @Published private(set) var agents: [Destination: LocalAgent]
    private let inputs = Inputs()
    private let hook = HookServer()
    let receiver = WebReceiver()
    private var pending = [UUID: InboundTicket]()
    private var timer: Timer?
    private var nextScan = Date.distantPast
    private var lastMaintenance = Date.distantPast
    private var bossSince = Date()
    private var legacyActive = false
    @Published private(set) var fridayMode: FridayMode = .off
    private var comparison: BossComparison?
    @Published private(set) var fridayHealth = FridayHealth()
    private lazy var fridayRuntime = FridayRuntime(support: legacy.support)
    private var restoreInbox: BossRestore?
    var ownsFriday: Bool { fridayHealth.role == "owner" }
    private var fridayDirectory: URL { journal.root.appendingPathComponent("Friday", isDirectory: true) }
    private var running = false
    private var dispatching = false
    private var toastTask: Task<Void, Never>?
    private let isolated: Bool
    var isolatedForUI: Bool { isolated }
    var executor: (Entry, Settings) async -> RunResult = Runner.run
    var menuUpdate: (() -> Void)?
    var resizeOnNavigation: (() -> Void)?
    @Published var page: Page = .home
    @Published var panel: Panel?
    @Published var error: String?
    @Published var toast = ""
    @Published var selectedApp: String?
    @Published var historyApp: String?
    @Published var filter: Kind?
    @Published var statusFilter: Stage?
    @Published var search = ""
    @Published var clock = Date()
    @Published private(set) var settings: Settings
    @Published private(set) var items = [Entry]()
    @Published private(set) var legacyState = ChannelState()
    @Published private(set) var hookState: HookInstaller.State = .absent
    @Published private(set) var sources = [Kind: String]()
    @Published var diagnostics = [Destination: String]()
    @Published var login = false
    private(set) var loadingLimit = 600
    init(
        journal: Journal, isolated: Bool = false, compatibility: Compatibility = Compatibility(),
        installer: HookInstaller = HookInstaller()
    ) throws {
        self.journal = journal
        self.settings = try journal.settings()
        self.legacy = compatibility
        self.installer = installer
        self.isolated = isolated
        agents = Dictionary(
            uniqueKeysWithValues: [Destination.codex, .harness].compactMap { t in
                LocalAgent.locate(t).map { (t, $0) }
            })
        _ = try journal.expire(recover: true)
        if !isolated {
            hookState = installer.state()
            legacyState = compatibility.state(
                includeBoss: settings.syncBoss, includeFriday: settings.syncFriday)
            login = SMAppService.mainApp.status == .enabled
        }
        try reload()
    }
    var awaiting: [Entry] { items.filter { $0.stage == .waiting } }
    var attention: [Entry] {
        let include = settings.syncFriday && settings.isActive(AppID.codex)
        return items.filter { $0.stage == .waiting || ($0.stage == .relayed && include) }
    }
    var approvals: [Entry] { items.filter { e in e.kind == .friday || e.kind == .codex || e.expires != nil } }
    var hookLive: Bool { hook.running }
    var activeCount: Int { items.filter { $0.stage == .running || $0.stage == .queued }.count }
    var canUseBoss: Bool { !legacyActive && fridayMode == .off }
    var sourcesOn: [Kind] {
        var list = [Kind]()
        if (settings.syncBoss && legacyState.bossInstalled) || settings.standaloneBoss { list.append(.boss) }
        if settings.syncFriday && legacyState.installedHook { list.append(.friday) }
        if hookLive { list.append(.codex) }
        if !settings.folder.isEmpty { list.append(.file) }
        if !settings.apps.isEmpty { list.append(.app) }
        if !settings.notices.isEmpty { list.append(.notification) }
        if settings.wake { list.append(.wake) }
        if settings.calendar { list.append(.calendar) }
        if settings.listen { list.append(.webhook) }
        return list
    }
    func start(loginLaunch: Bool = false) {
        guard !running else { return }
        running = true
        if !isolated {
            fridayMode = FridayMode.read(in: fridayDirectory)
            if fridayMode.comparing {
                comparison = BossComparison(directory: fridayDirectory)
                if CommandLine.arguments.contains("--request-boss-access"), !AXIsProcessTrusted() {
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                }
            }
            if fridayMode != .off {
                if loginLaunch && fridayMode == .primary { restoreInbox = BossRestore() }
                fridayRuntime.didChange = { [weak self] health in
                    guard let self else { return }
                    if self.fridayHealth.login != health.login {
                        self.login = SMAppService.mainApp.status == .enabled
                    }
                    self.fridayHealth = health
                }
                fridayRuntime.start(fridayMode)
            }
            configure(before: nil)
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pulse() }
            }
            if let timer { RunLoop.main.add(timer, forMode: .common) }
        }
        pulse()
    }
    func stop() {
        timer?.invalidate()
        timer = nil
        running = false
        inputs.stop()
        receiver.stop()
        hook.stop()
        if fridayMode != .off { fridayRuntime.stop() }
        releaseTickets()
    }
    var hasOwnHook: Bool { hookState == .existing || hookState == .stale }
    var appIDs: [String] {
        settings.appSources(
            boss: legacyState.bossInstalled, friday: legacyState.installedHook, ownHook: hasOwnHook)
    }
    func go(_ p: Page, app id: String? = nil) {
        selectedApp = id
        page = p
        panel = nil
        search = ""
        filter = nil
        historyApp = id
        statusFilter = nil
        toast = ""
        resizeOnNavigation?()
    }
    func back() {
        if let id = selectedApp, page != .app {
            go(.app, app: id)
            return
        }
        switch page {
        case .advanced, .connections, .rules: go(.settings)
        default: go(.home)
        }
    }
    func addApp(_ id: String, update: (inout Settings) -> Void) throws {
        guard id.validBundle, id != hubBundleID, !appIDs.contains(id) else {
            throw Issue.message("这个 App 已在列表中，或标识无效。")
        }
        var copy = settings
        copy.keepApp(id)
        update(&copy)
        try save(copy)
        go(.home)
    }
    func removeApp(_ id: String) {
        work {
            guard id != AppID.codex || !hasOwnHook else {
                throw Issue.message("请先移除本应用登记的 Codex 钩子。")
            }
            var copy = settings
            copy.removeApp(id)
            try save(copy)
            go(.home)
        }
    }
    func changeApp(_ id: String, _ edit: (inout Settings) -> Void) {
        change { s in
            s.keepApp(id)
            edit(&s)
        }
    }
    func tell(_ text: String) {
        toastTask?.cancel()
        toast = text
        toastTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 3_800_000_000) } catch { return }
            self?.toast = ""
        }
    }
    func fail(_ e: Error) { error = (e as? Issue)?.localizedDescription ?? e.localizedDescription }
    func work(_ callback: () throws -> Void) {
        do { try callback() } catch { fail(error) }
    }
    func save(_ input: Settings) throws {
        var updated = input
        if updated.syncFriday && updated.isActive(AppID.codex)
            && (!settings.syncFriday || !settings.isActive(AppID.codex))
        {
            updated.fridayAfter = Date()
        }
        guard updated.validSelection else { throw Issue.message("请检查 App 标识与数量。动态和通知各支持最多 30 个 App。") }
        var reset = 0
        for i in updated.rules.indices {
            let rule = updated.rules[i]
            guard rule.target.agent && !rule.requiresDecision else { continue }
            let changed =
                rule.automaticProfile != updated.profile(rule.target)
                || (rule.kind == .file && settings.folder != updated.folder)
                || (rule.kind == .app && updated.changesActivity(from: settings, for: rule))
            if changed {
                updated.rules[i].ask = true
                updated.rules[i].automaticProfile = nil
                reset += 1
            }
        }
        if settings.acceptsConfirmations
            && (!updated.acceptsConfirmations || settings.port != updated.port
                || settings.incomingGeneration != updated.incomingGeneration)
        {
            for event in try journal.active() where event.kind == .confirmation {
                try journal.transition(event, to: .expired, "本机接口暂停或变更，原请求已失效")
            }
            try reload()
        }
        try journal.save(updated)
        if reset > 0 { tell("来源或连接变更，相关规则已恢复为逐条确认。") }
        let old = settings
        settings = updated
        if running && !isolated { configure(before: old) }
        menuUpdate?()
    }
    func change(_ edit: (inout Settings) -> Void) {
        work {
            var s = settings
            edit(&s)
            try save(s)
        }
    }
    private func setStatus(_ kind: Kind, _ msg: String) {
        if sources[kind] != msg { sources[kind] = msg }
    }
    func reload() throws {
        clock = Date()
        let rows = try journal.recent(limit: loadingLimit)
        let known = Set(rows.map(\.id))
        items = rows + (try journal.active().filter { !known.contains($0.id) }.reversed())
        menuUpdate?()
    }
    func loadMore() {
        loadingLimit += 600
        work { try reload() }
    }
    func togglePaused() {
        change { $0.paused.toggle() }
        tell(settings.paused ? "已停止本应用接收新事件，已发出的任务不受影响。" : "已恢复，暂停期间的输入不会补发。")
    }
    private func releaseTickets() {
        for (id, ticket) in pending {
            ticket.finish("default")
            if let e = try? journal.entry(id) { _ = try? journal.transition(e, to: .expired, "监听已关闭，交还原会话") }
        }
        pending.removeAll()
        work { try reload() }
    }
    private func oldBossRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            !app.isTerminated && app.bundleIdentifier?.lowercased().hasSuffix(".bossdot") == true
        }
    }
    private var comparingBoss: Bool {
        fridayMode.comparing && settings.syncBoss && settings.isActive(AppID.boss)
    }
    private func currentChannels() -> ChannelState {
        var result = legacy.state(
            includeBoss: settings.syncBoss && !ownsFriday, includeFriday: settings.syncFriday)
        if ownsFriday && settings.syncBoss {
            result.bossInstalled = true
            result.installed = true
            result.bossOnline = fridayHealth.transportReady && fridayHealth.broker
            result.bossPage = fridayRuntime.lastBossState == "ready"
            result.owner = ["dot": "Friday", "codex": "Codex"][fridayHealth.primary] ?? "连接中"
        }
        if ownsFriday && settings.syncFriday {
            result.fridayOnline =
                result.fridayOnline && fridayHealth.phone && fridayHealth.connection == "online"
        }
        return result
    }
    func setBossOwner(_ primary: String) {
        work { try fridayRuntime.setOwner(primary) }
    }
    private func tickFriday(_ now: Date) {
        guard fridayMode != .off && !isolated else { return }
        let before = ownsFriday
        fridayRuntime.pulse(
            incumbent: legacyActive,
            phone: !settings.paused && settings.syncFriday && settings.isActive(AppID.codex), now: now)
        if before != ownsFriday {
            if ownsFriday {
                fridayMode = .primary
                comparison = nil
            }
            legacyState = currentChannels()
            if !settings.paused { configureInputs() }
        }
        if ownsFriday && !settings.paused && settings.syncBoss && settings.isActive(AppID.boss) {
            restoreInbox?.prepare()
        }
    }
    private func configureInputs() {
        var source = settings.activeInputs
        if fridayMode != .off {
            source.standaloneBoss =
                comparingBoss || (ownsFriday && settings.syncBoss && settings.isActive(AppID.boss))
        }
        inputs.bossSample = { [weak self] ready, trusted in
            guard let self else { return }
            if self.comparingBoss {
                self.work { try self.comparison?.check(ready: ready, trusted: trusted) }
            }
            if self.fridayMode != .off {
                self.fridayRuntime.listStatus(ready, trusted: trusted)
                if ready { self.restoreInbox?.ready() }
            }
        }
        inputs.configure(source, legacyActive: legacyActive && fridayMode == .off)
    }
    private func receiveInput(_ signal: Signal) {
        if signal.kind == .boss && fridayMode.comparing {
            if comparingBoss {
                work {
                    try fridayRuntime.retainDuringHandoff(signal)
                    try comparison?.observe(signal)
                }
            }
            return
        }
        if signal.kind == .boss && fridayMode != .off {
            guard ownsFriday && !settings.paused && settings.syncBoss && settings.isActive(AppID.boss) else {
                return
            }
            work { try fridayRuntime.submit(signal) }
        }
        accept(signal)
    }
    private func configure(before old: Settings?) {
        if old == nil || old?.paused != settings.paused || old?.syncBoss != settings.syncBoss
            || old?.syncFriday != settings.syncFriday || old?.pausedApps != settings.pausedApps
        {
            if old?.syncBoss != settings.syncBoss || old?.isActive(AppID.boss) != settings.isActive(AppID.boss)
            {
                bossSince = Date()
            }
            legacyActive = oldBossRunning()
            legacyState = currentChannels()
            nextScan = .distantPast
        }
        if settings.paused {
            inputs.stop()
            hook.stop()
            receiver.stop()
            releaseTickets()
            return
        }
        inputs.emit = { [weak self] signal in self?.receiveInput(signal) }
        inputs.status = { [weak self] source, msg in self?.setStatus(source, msg) }
        configureInputs()
        if old == nil || old?.paused != settings.paused || old?.port != settings.port
            || old?.listen != settings.listen || old?.incomingGeneration != settings.incomingGeneration
        {
            receiver.stop()
            if settings.listen {
                do {
                    let token = try Vault.read(settings.incomingGeneration)
                    receiver.onEvent = { [weak self] input in
                        guard let self else { return .error(503, "not_active") }
                        return input.respond(journal: self.journal, settings: self.settings) {
                            [weak self] entry in self?.onInsert(entry)
                        }
                    }
                    try receiver.start(port: settings.port, token: token)
                    setStatus(.webhook, "仅本机 · 127.0.0.1:\(receiver.boundPort)")
                } catch { setStatus(.webhook, error.localizedDescription) }
            } else {
                setStatus(.webhook, "未开启")
            }
        }
        configureHook()
    }
    private func configureHook() {
        guard hookState == .existing, settings.isActive(AppID.codex) else {
            if hook.running {
                hook.stop()
                releaseTickets()
            }
            return
        }
        guard !hook.running else { return }
        do {
            hook.acceptTicket = { [weak self] ticket in
                guard let self, self.settings.isActive(AppID.codex), self.hookState == .existing,
                    self.pending.count < 4,
                    ticket.alive
                else {
                    ticket.finish("default")
                    return
                }
                do {
                    if let event = try self.journal.ingest(
                        ticket.permission.signal, settings: self.settings,
                        ttl: ticket.deadline.timeIntervalSinceNow)
                    {
                        self.pending[event.id] = ticket
                        self.onInsert(event)
                    } else {
                        ticket.finish("default")
                    }
                } catch {
                    ticket.finish("default")
                    self.fail(error)
                }
            }
            try hook.start()
            setStatus(.codex, "已监听 · 需在 Codex 确认信任")
        } catch { setStatus(.codex, error.localizedDescription) }
    }
    func registerHook(_ value: Bool) {
        guard !isolated else { return }
        work {
            try installer.set(value)
            hookState = installer.state()
            configureHook()
            tell(value ? "已登记。请到 Codex 设置 → Hooks 审阅信任。" : "已移除本应用的钩子。")
        }
    }
    func refresh() {
        guard !isolated else { return }
        hookState = installer.state()
        agents = Dictionary(
            uniqueKeysWithValues: [Destination.codex, .harness].compactMap { t in
                LocalAgent.locate(t).map { (t, $0) }
            })
        diagnostics = [:]
        login = SMAppService.mainApp.status == .enabled
        configure(before: nil)
        pulse()
        tell("已重查本机状态。")
    }
    func pulse() {
        guard running else { return }
        let now = Date()
        tickFriday(now)
        if !pending.isEmpty || (!awaiting.isEmpty && (panel != nil || page == .approvals)) { clock = now }
        do {
            var changed = false
            for (id, t) in pending.filter({ !$0.value.alive }) {
                t.finish("default")
                pending[id] = nil
                if let e = try journal.entry(id), e.stage == .waiting {
                    try journal.transition(e, to: .expired, "请求已超时或原会话已结束")
                    changed = true
                }
            }
            if try journal.expire() > 0 { changed = true }
            if now.timeIntervalSince(lastMaintenance) > 3600 {
                lastMaintenance = now
                try journal.purge(before: now.addingTimeInterval(-Double(settings.historyDays) * 86400))
                changed = true
            }
            if !settings.paused && !isolated {
                inputs.pulse()
                if now >= nextScan {
                    nextScan = now.addingTimeInterval(4)
                    let oldActive = legacyActive
                    legacyActive = oldBossRunning()
                    if oldActive != legacyActive {
                        configureInputs()
                    }
                    if settings.readLegacy {
                        let status = currentChannels()
                        if legacyState != status { legacyState = status }
                        if status.installed || status.installedHook {
                            if try mirror(now: now) { changed = true }
                        }
                    }
                }
            }
            for e in items where e.stage == .relayed && now.timeIntervalSince(e.created) > 315 {
                if let current = try journal.entry(e.id), current.stage == .relayed {
                    try journal.transition(current, to: .uncertain, "未取得明确回执，请检查原会话")
                }
                changed = true
            }
            if changed { try reload() }
            dispatch()
        } catch { if self.error == nil { fail(error) } }
    }
    @discardableResult func mirror(now: Date) throws -> Bool {
        var changed = false
        if !ownsFriday && settings.syncBoss && settings.isActive(AppID.boss) {
            for s in legacy.newBoss(since: bossSince) {
                if let e = try journal.ingest(s, settings: settings) {
                    onInsert(e)
                    changed = true
                }
            }
            bossSince = max(bossSince, now.addingTimeInterval(-2))
        }
        guard settings.syncFriday, settings.isActive(AppID.codex) else { return changed }
        let since = now.addingTimeInterval(-min(86400, Double(settings.historyDays) * 86400))
        for a in legacy.recentApprovals(since: since) where a.started <= now {
            if a.started >= (settings.fridayAfter ?? .distantPast),
                try journal.ingest(a.signal, settings: settings, now: a.started) != nil
            {
                changed = true
            }
            guard let e = try journal.lookup(a.signal), e.stage == .relayed else { continue }
            if let decision = a.decision {
                let notice = decision == .confirmed ? "本机校验器记录同意，执行结果请查看原会话" : "本机校验器回报 · " + decision.title
                try journal.transition(e, to: decision, notice, now: a.ended ?? now)
                changed = true
            } else if now.timeIntervalSince(a.started) > 315 {
                try journal.transition(e, to: .uncertain, "未取得明确回执，请检查原会话")
                changed = true
            }
        }
        return changed
    }
    func accept(_ signal: Signal) {
        guard !settings.paused else { return }
        if let id = AppID.source(signal.kind, detail: signal.detail), settings.isPaused(id) { return }
        work { if let e = try journal.ingest(signal, settings: settings) { onInsert(e) } }
    }
    private func onInsert(_ e: Entry) {
        work { try reload() }
        if e.stage == .waiting && e.kind != .demo && settings.notify && !isolated {
            let content = UNMutableNotificationContent()
            content.title = "Mac 事件中心 · 有一条待确认"
            content.body = e.kind.title + "，打开应用查看详情。"
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: e.id.uuidString, content: content, trigger: nil))
        }
        dispatch()
    }
    func demo() {
        work {
            guard
                let e = try journal.ingest(
                    Signal(
                        kind: .demo, key: UUID().uuidString, title: "新增文件 · 面试安排.pdf",
                        detail: "这是一次本机演练。确认后将产生一条归档建议，真实文件、账号和审批均不受影响。"), settings: settings)
            else { return }
            onInsert(e)
            panel = .entry(e.id)
        }
    }
    func decision(_ e: Entry, _ allow: Bool) {
        work {
            guard e.stage == .waiting, !settings.paused || !allow else { throw Issue.message("请恢复接收后再确认。") }
            let next: Stage
            let note: String
            var result: String?
            if e.kind == .confirmation {
                guard settings.acceptsConfirmations, e.receiptScope == settings.incomingGeneration.sha256 else {
                    throw Issue.message("请求已经失效，未放行。")
                }
                _ = try journal.transition(
                    e, to: allow ? .confirmed : .denied, allow ? "你已同意，调用方可在有效期内查询。后续执行请在原程序确认。" : "你已拒绝本次请求。")
            } else if e.kind == .codex {
                guard let ticket = pending[e.id], ticket.alive else { throw Issue.message("原请求已失效，未放行。") }
                next = allow ? .confirmed : .denied
                note = allow ? "已同意一次，执行结果请看 Codex" : "已拒绝本次请求"
                let after = try journal.transition(e, to: next, note)
                pending[e.id] = nil
                if !ticket.finish(allow ? "allow" : "deny") {
                    try journal.transition(after, to: .uncertain, "未能确认决定送达，请回原会话检查。")
                }
            } else {
                if allow && e.profile != settings.profile(e.target) {
                    throw Issue.message("目标配置已变更，旧请求不能转发到新连接。")
                }
                next = allow ? (e.target == .inbox ? .completed : .queued) : .denied
                note = allow ? (next == .completed ? "已在本机确认" : "已确认本次派发，等待执行") : "你拒绝了这条请求，没有派发"
                if e.kind == .demo && allow { result = "建议归档到「求职 / 面试安排」。演练完成，没有读写实际文件。" }
                try journal.transition(e, to: next, note, result: result)
            }
            try reload()
            dispatch()
        }
    }
    func review(_ e: Entry) {
        work {
            guard available(e.target) else { throw Issue.message("请先在「设置 → Agent 与通知」配置目标。") }
            try journal.review(e, settings: settings)
            try reload()
        }
    }
    func cancel(_ e: Entry) {
        work {
            guard e.stage == .queued else { throw Issue.message("已开始处理，无法撤回。") }
            try journal.transition(e, to: .denied, "你取消了尚未送出的任务")
            try reload()
        }
    }
    func retry(_ e: Entry) {
        work {
            try journal.transition(e, to: .waiting, "准备重试，需要重新确认", result: "")
            try reload()
        }
    }
    private func dispatch() {
        guard running, !dispatching, !settings.paused else { return }
        work {
            guard let e = try journal.active().first(where: { $0.stage == .queued }) else { return }
            let s = settings
            if let ruleID = e.automaticRule {
                let event = Signal(kind: e.kind, key: e.id.uuidString, title: e.title, detail: e.detail)
                let match = s.rules.first { $0.matches(event) }
                guard e.appID.map({ !s.isPaused($0) }) ?? true, let rule = match, rule.id == ruleID,
                    !rule.requiresDecision, rule.task == e.task,
                    rule.target == e.target, rule.automaticProfile == e.profile,
                    e.profile == s.profile(e.target),
                    Date().timeIntervalSince(e.created) < 300
                else {
                    try journal.transition(e, to: .failed, "自动派发条件已变化或排队超过 5 分钟，需重新确认。")
                    try reload()
                    return
                }
            }
            let start = try journal.transition(e, to: .running, "正在交给 \(e.target.name)")
            try reload()
            dispatching = true
            Task { [weak self] in
                guard let self else { return }
                let response = await self.executor(start, s)
                self.dispatching = false
                self.work {
                    switch response {
                    case .done(let msg):
                        try self.journal.transition(start, to: .completed, "已取得回执", result: msg)
                    case .failed(let msg): try self.journal.transition(start, to: .failed, msg, result: msg)
                    case .uncertain(let msg):
                        try self.journal.transition(start, to: .uncertain, msg, result: msg)
                    }
                    try self.reload()
                }
                self.dispatch()
            }
        }
    }
}
