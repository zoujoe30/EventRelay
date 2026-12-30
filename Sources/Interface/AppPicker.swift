import EventKit
import SwiftUI

struct AppPicker: View {
    @EnvironmentObject var hub: Hub
    @HubState private var query = ""
    @HubState private var selected: SourceApp?
    @HubState private var found: [SourceApp] = []
    @HubState private var loaded = false
    var examples: [SourceApp]? = nil
    private var apps: [SourceApp] {
        let common =
            examples
            ?? SourceApp.suggested.map { AppCatalog.shared.get($0) }.filter {
                $0.url != nil || [AppID.codex, AppID.finder, AppID.calendar].contains($0.id)
                    || hub.appIDs.contains($0.id)
            }
        var seen = Set<String>()
        return (common + found).filter { seen.insert($0.id).inserted && $0.matches(query) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let app = selected {
                AddSource(app: app, known: hub.availableLegacy(app.id)) { selected = nil }
                    .id(app.id)
            } else {
                PanelHead(title: "添加 App")
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                    TextField("搜索这台 Mac 上的 App", text: $query).textFieldStyle(.plain)
                        .onSubmit { if let first = apps.first { choose(first) } }
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain).accessibilityLabel("清空搜索")
                    }
                }.boxInput()
                let results = apps
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(results) { app in
                            let connected = hub.appIDs.contains(app.id)
                            ListButton(title: app.name) {
                                choose(app)
                            } content: {
                                HStack(spacing: 11) {
                                    AppGlyph(app: app, size: 35)
                                    Text(app.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                    Spacer()
                                    if connected {
                                        Text("已添加").foregroundStyle(Ink.muted).font(.system(size: 12))
                                    }
                                    Chevron()
                                }.padding(.horizontal, 9).frame(height: 49)
                            }.help(app.id).accessibilityValue(connected ? "已添加" : "")
                        }
                        if results.isEmpty {
                            if loaded || examples != nil {
                                EmptyBlock(
                                    icon: "magnifyingglass", title: "找不到这个 App",
                                    subtitle: "可从其他位置选择已安装的 App。")
                            } else {
                                ProgressView().controlSize(.small).padding(.top, 24)
                            }
                        }
                    }.padding(.trailing, 4)
                }.id(query)
                Hairline()
                HStack {
                    Button("浏览其他 App…") { if let app = hub.browseApp() { choose(app) } }
                        .buttonStyle(.link)
                    Spacer()
                    SoftButton("取消") { hub.panel = nil }
                }
            }
        }.frame(width: 438, height: sheetHeight, alignment: .topLeading).shell()
            .task {
                guard !loaded, examples == nil else { return }
                let result = await Task.detached(priority: .userInitiated) {
                    SourceApp.discover(in: SourceApp.locations)
                }.value
                guard !Task.isCancelled else { return }
                found = result
                loaded = true
            }
    }
    var sheetHeight: CGFloat {
        guard let app = selected else { return 458 }
        return [AppID.boss, AppID.codex, AppID.calendar, AppID.finder].contains(app.id) ? 420 : 334
    }
    func choose(_ app: SourceApp) {
        AppCatalog.shared.remember(app)
        if hub.appIDs.contains(app.id) {
            hub.go(.app, app: app.id)
        } else {
            selected = app
        }
    }
}

struct AddSource: View {
    @EnvironmentObject var hub: Hub
    let app: SourceApp
    let known: ChannelState
    var back: () -> Void
    @HubState private var launch = false
    @HubState private var quit = false
    @HubState private var notice = false
    @HubState private var special = false
    @HubState private var folder = ""
    @HubState private var inProgress = false
    @HubState private var error = ""
    var id: String { app.id }
    var canSync: Bool {
        (id == AppID.boss && known.bossInstalled) || (id == AppID.codex && known.installedHook)
    }
    var canSetup: Bool { (id == AppID.codex || id == AppID.boss) && !canSync }
    var empty: Bool { !launch && !quit && !notice && !special && folder.isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                SmallTool("返回选择", "chevron.left", action: back)
                AppGlyph(app: app, size: 40)
                Text(app.name).font(.system(size: 19, weight: .semibold)).lineLimit(1)
                Spacer()
            }
            Text("选择要接收的事件").font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.muted)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if id == AppID.finder {
                        OptionRow("文件夹新增文件", folder.isEmpty ? "仅记录文件名，不读取内容。" : folder) {
                            SoftButton(folder.isEmpty ? "选择文件夹" : "更换", small: true) {
                                if let path = hub.chooseFolder() { folder = path }
                            }
                            if !folder.isEmpty { Button("取消") { folder = "" }.buttonStyle(.link) }
                        }.padding(.vertical, 7)
                    } else if id == AppID.calendar {
                        option("日程即将开始", "提前 10 分钟提醒，默认隐藏标题。添加时需授权日历。", $special)
                    } else if canSync {
                        option(
                            id == AppID.boss ? "新消息" : "审批请求",
                            hub.ownsFriday
                                ? (id == AppID.boss ? "核对 BOSS 消息列表，提醒主处理方。" : "在 Friday 的 iMessage 私聊中确认。")
                                : (id == AppID.boss ? "从原有 BOSS 通道同步。" : "通过 Friday 私聊确认，只同步状态。"), $special)
                    } else if canSetup {
                        Hint(id == AppID.boss ? "添加后可在详情中开启独立的新消息监听。" : "添加后可在详情中检查本机审批。").padding(.vertical, 9)
                    }
                    option("新通知", "只记录通知到达，不含正文。部分系统可能收不到信号。", $notice)
                    option("打开 App", "", $launch)
                    option("退出 App", "", $quit)
                    if id == AppID.codex && app.url?.lastPathComponent == "ChatGPT.app" {
                        Hint("普通事件对应整款 ChatGPT App。").padding(.top, 8)
                    }
                }.padding(.trailing, 5)
            }
            if !error.isEmpty { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red) }
            HStack {
                Spacer()
                SoftButton("取消") { hub.panel = nil }.keyboardShortcut(.cancelAction)
                SoftButton(empty && canSetup ? "添加并设置" : "添加", primary: true) { commit() }
                    .keyboardShortcut(.defaultAction).disabled(empty && !canSetup)
            }
        }.disabled(inProgress).interactiveDismissDisabled(inProgress)
            .onAppear {
                if canSync || id == AppID.calendar {
                    special = true
                } else if id == AppID.mail {
                    notice = true
                } else if !canSetup && id != AppID.finder {
                    launch = true
                }
            }
    }
    func option(_ title: String, _ hint: String, _ binding: Binding<Bool>) -> some View {
        VStack(spacing: 0) {
            OptionRow(title, hint) { SwitchButton(binding.wrappedValue, title) { binding.wrappedValue = $0 } }
                .padding(.vertical, 10)
            Hairline()
        }
    }
    func commit() {
        guard !inProgress else { return }
        inProgress = true
        Task { @MainActor in
            defer { inProgress = false }
            do {
                if id == AppID.calendar && special {
                    guard try await EKEventStore().requestFullAccessToEvents() else {
                        error = "日历未授权。可以取消此项，或在系统设置中允许访问。"
                        return
                    }
                }
                guard case .addApp = hub.panel else { return }
                try hub.addApp(id) { s in
                    if launch { s.setMoment(.launch, for: id, enabled: true) }
                    if quit { s.setMoment(.quit, for: id, enabled: true) }
                    if notice { s.setNotices(true, for: id) }
                    if id == AppID.finder { s.folder = folder }
                    if id == AppID.calendar {
                        s.calendar = special
                        s.calendarTitle = false
                    }
                    if id == AppID.boss { s.bossMirror = canSync && special }
                    if id == AppID.codex { s.fridayMirror = canSync && special }
                }
                if empty && canSetup { hub.go(.app, app: id) }
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct PlanReview: View {
    @EnvironmentObject var hub: Hub
    let plan: AppPlan
    var app: SourceApp { AppCatalog.shared.get(plan.app) }
    var problem: String? {
        if app.url == nil { return "未找到这个 App。请核对方案中的 App 标识。" }
        do {
            _ = try plan.merging(into: hub.settings, hasSpecial: hub.sourcesOn.contains(plan.event.kind))
        } catch { return error.localizedDescription }
        return nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHead(title: "核对 Agent 方案")
            HStack(spacing: 12) {
                AppGlyph(app: app, size: 45)
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(plan.app).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                        .textSelection(.enabled)
                }
            }
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    row("新增规则", plan.rule.name)
                    row("接收事件", plan.event.title)
                    if !plan.rule.contains.isEmpty { row("包含", plan.rule.contains) }
                    row("交给", plan.target.name + " · 逐条确认")
                    row("任务", plan.rule.task)
                    if let problem {
                        Text(problem).foregroundStyle(Ink.amber)
                    } else {
                        if hub.settings.rules.contains(where: plan.overlaps) {
                            Hint("已有规则优先匹配。这条规则将添加在末尾。")
                        }
                        if !hub.available(plan.target) { Hint("目标尚未连接，稍后可在「设置 → Agent 与通知」配置。") }
                        if !hub.settings.isActive(plan.app) { Hint("会保留已有的暂停状态。") }
                        if plan.event == .notification { Hint("只记录通知到达，不读取通知正文。系统可能不提供此信号。") }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 6).textSelection(.enabled)
            }
            Hairline()
            Hint("仅在你确认后启用所列事件和规则。应用方案不调用模型，之后每次派发仍需你确认，可能消耗账号额度。")
            HStack {
                Spacer()
                SoftButton("取消") { hub.panel = nil }
                SoftButton("应用方案", primary: true) { apply() }.disabled(problem != nil)
            }
        }.frame(width: 462, height: 476).shell()
    }
    func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(title).foregroundStyle(Ink.muted).frame(width: 60, alignment: .leading)
            Text(value).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 14))
    }
    func apply() {
        guard problem == nil, case .plan(let current) = hub.panel, current == plan else { return }
        hub.work {
            try hub.save(plan.merging(into: hub.settings, hasSpecial: hub.sourcesOn.contains(plan.event.kind)))
            hub.go(.app, app: plan.app)
            hub.tell("已添加「\(plan.rule.name)」，新任务会逐条确认。")
        }
    }
}

struct AgentInstructionsButton: View {
    @EnvironmentObject var hub: Hub
    let id: String?
    var body: some View {
        Button {
            let board = NSPasteboard.general
            board.clearContents()
            if board.setString(AppPlan.instructions(for: id), forType: .string) {
                hub.tell("已拷贝配置说明。粘贴给 Agent，再告诉它你的需求。")
            } else {
                hub.error = "无法拷贝到剪贴板。"
            }
        } label: {
            Label("拷贝给 Agent 的说明", systemImage: "doc.on.doc").font(.system(size: 12))
        }.buttonStyle(.plain).foregroundStyle(Ink.blue)
            .help(id.map { "只拷贝配置格式和 App 标识 " + $0 } ?? "仅拷贝配置格式")
    }
}
