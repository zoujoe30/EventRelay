import AppKit
import SwiftUI

struct ReceiverEditor: View {
    @EnvironmentObject var hub: Hub
    @HubState private var port: String
    @HubState private var enabled: Bool
    @HubState private var requests: Bool
    @HubState private var confirm = false
    @HubState private var feedback = ""
    init(settings: Settings) {
        _port = State(initialValue: String(settings.port))
        _enabled = State(initialValue: settings.listen)
        _requests = State(initialValue: settings.confirmations == true)
    }
    var sample: String {
        "curl --noproxy '*' http://127.0.0.1:\(UInt16(port) ?? hub.settings.port)/v1/events \\\n  -H \"Authorization: Bearer $HUB_TOKEN\" \\\n  -H 'Content-Type: application/json' \\\n  -d '{\"id\":\"hello-1\",\"title\":\"本机测试\",\"detail\":\"来自脚本\"}'"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            PanelHead(title: "本机 Webhook")
            OptionRow("允许本机提交事件", "只绑定 127.0.0.1。首次启用时会生成一个存入钥匙串的随机令牌。") {
                SwitchButton(enabled, "启用接口") { enabled = $0 }
            }
            if enabled {
                OptionRow("允许本机工作流请求确认", "仅能提问和查询本次选择。每条须由你在此应用确认，3 分钟有效。") {
                    SwitchButton(requests, "允许工作流确认") { requests = $0 }
                }
            }
            HStack {
                Text("端口").fontWeight(.medium)
                TextField("47831", text: $port).boxInput().frame(width: 110)
                Spacer()
                Chip(
                    label: hub.receiver.running ? "正在监听 \(hub.receiver.boundPort)" : "未运行",
                    color: hub.receiver.running ? Ink.mint : Ink.muted)
                SoftButton("应用设置", primary: true, small: true) { apply() }
            }
            Hairline()
            if !hub.settings.incomingGeneration.isEmpty {
                HStack {
                    SoftButton("复制令牌", "doc.on.doc", small: true) {
                        do {
                            try hub.copyToken()
                            feedback = "令牌已复制。剪贴板未被改写时，45 秒后会清除。"
                        } catch { feedback = error.localizedDescription }
                    }
                    SoftButton("轮换令牌", small: true) { confirm = true }
                    Spacer()
                    SoftButton("停用并删除令牌", small: true, destructive: true) { apply(forget: true) }
                }
            }
            if !feedback.isEmpty { Text(feedback).font(.system(size: 12)).foregroundStyle(Ink.blue) }
            HStack {
                Text("调用示例").font(.headline)
                Spacer()
                SoftButton("复制示例", small: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sample, forType: .string)
                    feedback = "已复制示例，不含令牌。"
                }
            }
            Text(sample).font(.system(size: 12, design: .monospaced)).lineSpacing(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12).background(
                    Ink.base, in: RoundedRectangle(cornerRadius: 10))
            Hint("请先将令牌放入当前终端的 HUB_TOKEN。重复的 id 不会重复派发。请勿在 URL、日志和分享的配置中附带令牌。")
        }.frame(width: 535).shell()
            .alert("轮换后旧令牌将失效", isPresented: $confirm) {
                Button("取消", role: .cancel) {}
                Button("轮换") { apply(rotate: true) }
            }
    }
    func apply(rotate: Bool = false, forget: Bool = false) {
        guard let p = UInt16(port), p > 1023 else {
            feedback = "端口应为 1024 至 65535。"
            return
        }
        guard !enabled || !hub.settings.paused || forget else {
            feedback = "请先恢复事件接收。"
            return
        }
        do {
            try hub.setupServer(port: p, enabled: enabled, requests: requests, rotate: rotate, forget: forget)
            if forget { enabled = false }
            if !enabled { requests = false }
            feedback = forget ? "令牌已删除。" : "设置已保存。"
        } catch { feedback = error.localizedDescription }
    }
}
extension Hub {
    func labels(for id: String) -> [String] {
        var labels: [String] = []
        let s = settings
        switch id {
        case AppID.boss:
            if s.standaloneBoss || (s.syncBoss && (legacyState.bossInstalled || s.bossMirror == true)) {
                labels.append("新消息")
            }
        case AppID.codex:
            if s.syncFriday && (legacyState.installedHook || s.fridayMirror == true) {
                labels.append("审批请求 · Friday")
            }
            if hasOwnHook { labels.append("本机审批") }
        case AppID.calendar:
            if s.calendar { labels.append("日程即将开始") }
        case AppID.finder:
            if !s.folder.isEmpty { labels.append("新增文件") }
        default: break
        }
        if s.notices.contains(id) { labels.append("新通知") }
        for moment in AppMoment.allCases where s.captures(moment, for: id) { labels.append(moment.label) }
        return labels
    }
    func status(for id: String) -> (String, Color) {
        let s = settings
        if !s.isActive(id) { return ("已暂停", Ink.faint) }
        if labels(for: id).isEmpty { return ("未启用", Ink.muted) }
        if id == AppID.boss {
            if s.standaloneBoss && canUseBoss && sources[.boss] != "列表已就绪" { return ("检查列表", Ink.amber) }
            if s.syncBoss && (legacyState.bossInstalled || s.bossMirror == true) && !s.standaloneBoss {
                if !legacyState.bossOnline { return ("离线", Ink.amber) }
                if !legacyState.bossPage { return ("检查列表", Ink.amber) }
            }
        }
        if id == AppID.codex {
            if hasOwnHook && !hookLive { return ("检查接入", Ink.amber) }
            if s.syncFriday && (legacyState.installedHook || s.fridayMirror == true) {
                if legacyState.legacyPaused { return ("通道暂停", Ink.amber) }
                if !legacyState.fridayOnline { return ("离线", Ink.amber) }
                if !legacyState.paired || !legacyState.verified { return ("待配对", Ink.amber) }
            }
        }
        if id == AppID.calendar && s.calendar && sources[.calendar]?.contains("未开启") == true {
            return ("检查权限", Ink.amber)
        }
        if id == AppID.finder && !s.folder.isEmpty, let state = sources[.file], !state.hasPrefix("已监听") {
            return ("检查目录", Ink.amber)
        }
        if s.notices.contains(id), let state = sources[.notification],
            state.contains("不可用") || state.contains("中断")
        {
            return ("检查通知", Ink.amber)
        }
        return ("已开启", Ink.mint)
    }
    func availableLegacy(_ id: String) -> ChannelState {
        if isolatedForUI { return legacyState }
        if id == AppID.boss && !settings.syncBoss { return legacy.state(includeFriday: false) }
        if id == AppID.codex && !settings.syncFriday { return legacy.state(includeBoss: false) }
        return legacyState
    }
}

struct AppSourceRow: View {
    @EnvironmentObject var hub: Hub
    let app: SourceApp
    var body: some View {
        let labels = hub.labels(for: app.id)
        let status = hub.status(for: app.id)
        ListButton(title: app.name) {
            hub.go(.app, app: app.id)
        } content: {
            HStack(spacing: 14) {
                AppGlyph(app: app, size: 46)
                VStack(alignment: .leading, spacing: 5) {
                    Text(app.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(labels.isEmpty ? "选择要接收的事件" : labels.joined(separator: "  ·  "))
                        .font(.system(size: 13)).lineLimit(1).foregroundStyle(Ink.muted)
                }
                Spacer(minLength: 8)
                HStack(spacing: 7) {
                    StateDot(color: status.1)
                    Text(status.0).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.fixedSize()
                Chevron()
            }.padding(.horizontal, 19).frame(height: 81)
        }.accessibilityValue((labels + [status.0]).joined(separator: "，"))
    }
}

struct AppDetail: View {
    @EnvironmentObject var hub: Hub
    let app: SourceApp
    @HubState private var removing = false
    @HubState private var showAX = false
    @HubState private var hookConfirm = false
    @HubState private var previous = ChannelState()
    var id: String { app.id }
    var s: Settings { hub.settings }
    var isBoss: Bool { id == AppID.boss }
    var isCodex: Bool { id == AppID.codex }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            let paused = s.isPaused(id)
            HStack {
                Text("接收的事件").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(paused ? "恢复接收" : "暂停接收") {
                    hub.change { $0.setPaused(!paused, for: id) }
                }.buttonStyle(.link).foregroundStyle(Ink.blue).font(.system(size: 13))
            }
            if paused || s.paused {
                Hint(s.paused ? "事件中心已暂停。恢复后将按以下选择接收新事件。" : "这个 App 已暂停，已选事件和规则会保留。")
            }
            Tile(0) {
                VStack(spacing: 0) {
                    specialEvents
                    EventOption(
                        "新通知", "只记录通知到达，不含正文。系统日志不可见时可能漏报。",
                        enabled: s.notices.contains(id)
                    ) { on in hub.change { $0.setNotices(on, for: id) } }
                    ForEach(AppMoment.allCases) { moment in
                        Hairline().padding(.leading, 18)
                        EventOption(moment.label + " App", enabled: s.captures(moment, for: id)) { on in
                            hub.change { $0.setMoment(moment, for: id, enabled: on) }
                        }
                    }
                }
            }
            if isCodex && app.url?.lastPathComponent == "ChatGPT.app" {
                Hint("通知、打开和退出对应整款 ChatGPT App。审批请求只来自 Codex。")
            }
            if isBoss && hub.legacyState.bossInstalled && !hub.ownsFriday {
                Hint("同步只影响事件中心。关闭或移除后，原有 BOSS 监听仍独立运行。")
            }
            if !isCodex || s.apps.contains(id) || s.notices.contains(id) || !hub.rules(for: id).isEmpty {
                let assigned = hub.rules(for: id).filter(\.enabled)
                Tile(0) {
                    ListButton(title: "处理规则") {
                        hub.go(.rules, app: id)
                    } content: {
                        HStack(spacing: 12) {
                            Text("处理规则").font(.system(size: 14, weight: .medium)).settingHelp(.rules)
                            Spacer()
                            Text(assigned.isEmpty ? "仅记录普通事件" : "\(assigned.count) 条已启用")
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                            Chevron()
                        }.padding(.horizontal, 18).frame(height: 51)
                    }
                }
            }
            HStack {
                Button("移除 App") { removing = true }.buttonStyle(.plain).foregroundStyle(Ink.red)
                    .disabled(isCodex && hub.hasOwnHook)
                    .help(isCodex && hub.hasOwnHook ? "请先移除本应用登记的钩子" : "从本机事件来源移除")
                Spacer()
                AgentInstructionsButton(id: id)
            }.padding(.horizontal, 3)
        }.onAppear { previous = hub.availableLegacy(id) }
            .alert("移除「\(app.name)」？", isPresented: $removing) {
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { hub.removeApp(id) }
            } message: {
                Text("停止在事件中心接收此 App 的新事件，停用它的专属规则。保留历史记录、待确认的任务和原有外部服务。")
            }
            .alert("启用 BOSS 独立监听？", isPresented: $showAX) {
                Button("取消", role: .cancel) {}
                Button("前往授权") {
                    hub.changeApp(id) { $0.standaloneBoss = true }
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                }
            } message: {
                Text("需授权辅助功能，权限范围较广。此来源只核对 BOSS「消息 → 聊天 → 全部」的列表变化。")
            }
            .alert(hub.hookState == .absent ? "登记 Codex 权限钩子？" : "移除 Mac 事件中心钩子？", isPresented: $hookConfirm) {
                Button("取消", role: .cancel) {}
                Button(hub.hookState == .absent ? "登记" : "移除") { hub.registerHook(hub.hookState == .absent) }
            } message: {
                Text("仅修改 ~/.codex/hooks.json 中本应用的 Bash PermissionRequest 项并保留备份。登记后需在 Codex 的 Hooks 设置中审阅信任。")
            }
    }

    @ViewBuilder var specialEvents: some View {
        if isBoss {
            if hub.ownsFriday || previous.bossInstalled || hub.legacyState.bossInstalled || s.bossMirror == true
            {
                EventOption("新消息", bossHint, enabled: s.syncBoss) { on in
                    hub.changeApp(id) { $0.bossMirror = on }
                }
                Hairline().padding(.leading, 18)
            }
            if hub.ownsFriday && s.syncBoss {
                OptionRow("主处理", "只影响之后的新消息。回复前仍需你逐条确认。") {
                    Picker("主处理", selection: Binding(get: { hub.fridayHealth.primary }, set: hub.setBossOwner))
                    {
                        if hub.fridayHealth.primary == "unknown" { Text("连接中").tag("unknown") }
                        Text("Friday").tag("dot")
                        Text("Codex").tag("codex")
                    }.labelsHidden().frame(width: 108).disabled(!hub.fridayHealth.broker)
                }.padding(.horizontal, 18).padding(.vertical, 10)
                Hairline().padding(.leading, 18)
            }
            if hub.fridayMode == .off
                && ((hub.canUseBoss && !(s.syncBoss && hub.legacyState.bossInstalled)) || s.standaloneBoss)
            {
                EventOption(
                    "独立监听新消息",
                    !hub.canUseBoss
                        ? "原有服务正在运行，独立监听已让出。"
                        : s.standaloneBoss ? (hub.sources[.boss] ?? "检查消息列表中") : "需要辅助功能，只核对 BOSS 消息列表。",
                    enabled: s.standaloneBoss
                ) { on in
                    if on && !AXIsProcessTrusted() {
                        showAX = true
                    } else {
                        hub.changeApp(id) { $0.standaloneBoss = on }
                    }
                }
                if s.standaloneBoss && !AXIsProcessTrusted() && hub.canUseBoss {
                    Button("检查辅助功能权限") { showAX = true }.buttonStyle(.link).padding(.bottom, 13)
                }
                Hairline().padding(.leading, 18)
            }
        }
        if isCodex {
            if previous.installedHook || hub.legacyState.installedHook || s.fridayMirror == true {
                EventOption("审批请求", fridayHint, enabled: s.syncFriday) { on in
                    hub.changeApp(id) { $0.fridayMirror = on }
                }
                Hairline().padding(.leading, 18)
            }
            if hub.hookState != .conflict || !(previous.installedHook || hub.legacyState.installedHook) {
                OptionRow("本机审批", hookDescription) {
                    if hub.hookState == .absent { SoftButton("登记钩子", small: true) { hookConfirm = true } }
                    if hub.hasOwnHook {
                        SoftButton("移除钩子", small: true, destructive: true) { hookConfirm = true }
                    }
                }.padding(.horizontal, 18).padding(.vertical, 9)
                Hairline().padding(.leading, 18)
            }
        }
        if id == AppID.finder {
            OptionRow(
                "文件夹新增文件",
                s.folder.isEmpty ? "仅记录文件名，不读取内容和子目录。" : s.folder + "\n" + (hub.sources[.file] ?? "只记录新文件名")
            ) {
                SoftButton(s.folder.isEmpty ? "选择文件夹" : "更换", small: true, action: hub.pickFolder)
                if !s.folder.isEmpty {
                    SoftButton("停用", small: true) { hub.changeApp(id) { $0.folder = "" } }
                }
            }.padding(.horizontal, 18).padding(.vertical, 9)
            Hairline().padding(.leading, 18)
        }
        if id == AppID.calendar {
            EventOption(
                "日程即将开始", s.calendar ? hub.sources[.calendar] ?? "提前 10 分钟提醒" : "提前 10 分钟提醒。需要日历访问权限。",
                enabled: s.calendar, update: hub.requestCalendar)
            Hairline().padding(.leading, 18)
            if s.calendar {
                EventOption("包含日程标题", enabled: s.calendarTitle) { on in
                    hub.changeApp(id) { $0.calendarTitle = on }
                }
                Hairline().padding(.leading, 18)
            }
        }
    }
    var bossHint: String {
        if hub.fridayMode == .primary {
            if !s.syncBoss { return "开启后核对消息列表，提醒主处理方。" }
            if !hub.ownsFriday { return "正在等待接管，检查连接和授权。" }
            if !AXIsProcessTrusted() { return "请在系统设置中允许「Mac 事件中心」使用辅助功能。" }
            if !hub.legacyState.bossPage { return "请切回 BOSS 的「消息 → 聊天 → 全部」。" }
            if !hub.fridayHealth.broker { return "正在恢复本机收件服务。" }
            if !hub.fridayHealth.transportReady { return "Friday 连接中，未送达的来信暂存本机。" }
            return hub.fridayHealth.primary == "codex" ? "交给 Codex 检查，回复前需你确认。" : "提醒 Friday，Codex 只读备份。"
        }
        if !s.syncBoss { return "从原有 BOSS 通道同步来信信号。" }
        if hub.fridayMode.comparing {
            return "独立监听核对中 · " + (hub.sources[.boss] ?? "准备读取列表") + "。仅原通道发送提醒。"
        }
        if !hub.legacyState.bossOnline { return "原通道离线，请检查 BOSS 监听服务。" }
        if !hub.legacyState.bossPage { return "请切回 BOSS 的「消息 → 聊天 → 全部」。" }
        return "从原通道同步来信信号，不自动回复。"
    }
    var fridayHint: String {
        let state = hub.legacyState
        if hub.fridayMode == .primary {
            if !s.syncFriday { return "开启后将可确认的请求发到 Friday 私聊。" }
            if state.legacyPaused { return "手机审批已暂停。请在 Codex 原会话核对。" }
            if !state.paired || !state.verified { return "请检查已配对的本机审批校验器。" }
            if !state.fridayOnline { return "手机审批离线，仍可在 Codex 原会话确认。" }
            return "在 Friday 的 iMessage 私聊里点选。每次决定只对原请求有效。"
        }
        if !s.syncFriday { return "同步 Friday 的审批状态。关闭不影响原通道。" }
        if state.legacyPaused { return "原审批已暂停。请检查 Friday 私聊审批服务。" }
        if !state.fridayOnline { return "Friday 通道离线。请在 Codex 原会话核对。" }
        if !state.paired || !state.verified { return "Friday 正在等待配对或校验。" }
        return "在 Friday 的 iMessage 私聊中确认。这里只同步状态。"
    }
    var hookDescription: String {
        switch hub.hookState {
        case .existing: return (hub.sources[.codex] ?? "已登记") + "。仅支持指定的短命令。"
        case .absent: return "可选，仅处理受支持的终端权限请求。"
        case .conflict: return "已有审批处理程序，继续使用原通道。"
        case .stale: return "版本或位置变更，请移除旧登记后重新登记并审阅。"
        case .unsafe: return "无法识别已有配置，未修改。"
        }
    }
}

struct EventOption: View {
    let title: String
    let hint: String
    let enabled: Bool
    let update: (Bool) -> Void
    private var topic: SettingHelp?
    init(_ topic: SettingHelp, enabled: Bool, update: @escaping (Bool) -> Void) {
        self.init(topic.rawValue, enabled: enabled, update: update)
        self.topic = topic
    }
    init(_ title: String, _ hint: String = "", enabled: Bool, update: @escaping (Bool) -> Void) {
        self.title = title
        self.hint = hint
        self.enabled = enabled
        self.update = update
    }
    var body: some View {
        OptionRow(title, hint, topic: topic) { SwitchButton(enabled, title, update) }
            .padding(.horizontal, 18).padding(.vertical, hint.isEmpty ? 10 : 12)
    }
}
