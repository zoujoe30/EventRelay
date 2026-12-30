import SwiftUI

struct Dashboard: View {
    @ObservedObject var hub: Hub
    var body: some View {
        VStack(spacing: 0) {
            if hub.page != .home {
                InnerHeader().frame(maxWidth: 760).padding(.horizontal, 28).settingHelpLayer().zIndex(1)
            }
            ScrollView {
                Group {
                    switch hub.page {
                    case .home: AppHome()
                    case .app:
                        if let id = hub.selectedApp { AppDetail(app: AppCatalog.shared.get(id)) }
                    case .events: EventList(approvals: false)
                    case .approvals: EventList(approvals: true)
                    case .rules: RuleList()
                    case .connections: ConnectorList()
                    case .settings: SettingsPage()
                    case .advanced: AdvancedSettings()
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 28).padding(.bottom, 24).padding(.top, hub.page == .home ? 17 : 3)
                .frame(maxWidth: .infinity)
            }.settingHelpLayer().id(hub.page)
            if hub.page == .home {
                HomeFooter().frame(maxWidth: 760).padding(.horizontal, 28)
            }
        }.foregroundStyle(Ink.text).background(Ink.base.ignoresSafeArea()).tint(Ink.blue)
            .frame(minWidth: 580, minHeight: 310)
            .overlay(alignment: .bottom) {
                if !hub.toast.isEmpty {
                    Text(hub.toast).font(.system(size: 13, weight: .medium)).padding(.vertical, 11).padding(
                        .horizontal, 21
                    )
                    .foregroundStyle(Ink.paper).background(Ink.text, in: Capsule()).shadow(radius: 8).padding(
                        .bottom, 18
                    )
                    .allowsHitTesting(false)
                }
            }
            .sheet(item: $hub.panel) { who in
                Group {
                    switch who {
                    case .plan(let plan): PlanReview(plan: plan)
                    case .entry(let id): EventDetail(id: id)
                    case .follow(let e): FollowEditor(parent: e)
                    case .rule(let rule): RuleEditor(rule: rule)
                    case .templates: Templates()
                    case .addApp: AppPicker()
                    case .credentials(let t): CredentialEditor(target: t, settings: hub.settings)
                    case .receiver: ReceiverEditor(settings: hub.settings)
                    case .info: PrivacyInfo()
                    }
                }.environmentObject(hub)
                    .alert(
                        "请检查",
                        isPresented: Binding(get: { hub.error != nil }, set: { if !$0 { hub.error = nil } })
                    ) {
                        Button("知道了") { hub.error = nil }
                    } message: {
                        Text(hub.error ?? "")
                    }
            }
            .alert(
                "请检查",
                isPresented: Binding(
                    get: { hub.panel == nil && hub.error != nil }, set: { if !$0 { hub.error = nil } })
            ) {
                Button("知道了") { hub.error = nil }
            } message: {
                Text(hub.error ?? "")
            }
            .environmentObject(hub)
    }
}

private struct InnerHeader: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        HStack(spacing: 11) {
            SmallTool("返回", "chevron.left", action: hub.back).keyboardShortcut("[", modifiers: .command)
            if let id = hub.selectedApp, hub.page == .app {
                let app = AppCatalog.shared.get(id)
                AppGlyph(app: app, size: 38)
                Text(app.name).font(.system(size: 21, weight: .semibold)).lineLimit(1).help(app.id)
            } else {
                Text(hub.page.label).font(.system(size: 21, weight: .semibold)).lineLimit(1)
                    .settingHelp(hub.page == .rules ? .rules : nil)
                if let id = hub.selectedApp {
                    Text("·  " + AppCatalog.shared.get(id).name).foregroundStyle(Ink.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            switch hub.page {
            case .app:
                if let id = hub.selectedApp {
                    SmallTool("查看此 App 的记录", "clock.arrow.circlepath") { hub.go(.events, app: id) }
                }
            case .rules:
                if hub.selectedApp == nil {
                    Menu {
                        Button("从模板创建") { hub.panel = .templates }
                        Button("导入规则…", action: hub.importRules)
                        Button("导出全部规则…", action: hub.exportRules).disabled(hub.settings.rules.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.system(size: 18))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(
                        "更多规则操作")
                }
                SoftButton("新建规则", "plus", primary: true) { hub.newRule(for: hub.selectedApp) }
            case .events:
                if !hub.approvals.isEmpty && hub.selectedApp == nil {
                    SmallTool("审批记录", "checkmark.shield") { hub.go(.approvals) }
                }
            case .connections, .advanced:
                SmallTool("重新检测", "arrow.clockwise", action: hub.refresh)
            default: EmptyView()
            }
        }.frame(height: 70)
    }
}

private struct HomeFooter: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        HStack(spacing: 14) {
            StateDot(color: hub.settings.paused ? Ink.amber : Ink.mint)
            Text(hub.settings.paused ? "已暂停接收" : "运行中").font(.system(size: 12))
                .foregroundStyle(Ink.muted).padding(.leading, -7)
            if hub.settings.paused {
                Button("恢复接收", action: hub.togglePaused).buttonStyle(.link)
            }
            Spacer()
            SmallTool("历史记录", "clock.arrow.circlepath", showText: true) { hub.go(.events) }
                .keyboardShortcut("y", modifiers: .command)
            SmallTool("设置", "gearshape") { hub.go(.settings) }.keyboardShortcut(",", modifiers: .command)
        }.frame(height: 50).padding(.bottom, 7)
    }
}

private struct AppHome: View {
    @EnvironmentObject var hub: Hub
    private var attention: [Entry] { hub.attention }
    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack {
                Text("事件来源").font(.system(size: 25, weight: .bold))
                Spacer()
                SoftButton("添加 App", "plus", primary: true) { hub.panel = .addApp }
                    .keyboardShortcut("n", modifiers: .command)
            }
            if let first = attention.first {
                ListButton(title: attention.count == 1 ? "查看待确认请求" : "查看全部待确认请求") {
                    if attention.count == 1 { hub.panel = .entry(first.id) } else { hub.go(.approvals) }
                } content: {
                    HStack(spacing: 13) {
                        Image(systemName: "checkmark.shield").font(.system(size: 19)).foregroundStyle(Ink.amber)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(
                                attention.count > 1
                                    ? "\(attention.count) 条请求待确认"
                                    : (first.stage == .relayed ? "请在 Friday 私聊确认" : "待你确认")
                            )
                            .font(.system(size: 14, weight: .semibold))
                            Text(first.title).lineLimit(1).font(.system(size: 13)).foregroundStyle(Ink.muted)
                        }
                        Spacer()
                        Chevron()
                    }.padding(.horizontal, 18).padding(.vertical, 13)
                }.background(Ink.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
            }
            let apps = hub.appIDs
            if apps.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: "square.stack.3d.up").font(.system(size: 32, weight: .light))
                        .foregroundStyle(Ink.muted).padding(.bottom, 5)
                    Text("还没有接入 App").font(.system(size: 16, weight: .semibold))
                    Hint("打开 Agent 准备的方案，或添加一个 App。")
                    AgentInstructionsButton(id: nil).padding(.top, 3)
                }.frame(maxWidth: .infinity).frame(minHeight: 155)
            } else {
                Tile(0) {
                    LazyVStack(spacing: 0) {
                        ForEach(apps, id: \.self) { id in
                            if id != apps.first { Hairline().padding(.leading, 80) }
                            AppSourceRow(app: AppCatalog.shared.get(id))
                        }
                    }
                }
            }
        }
    }
}

struct EventRow: View {
    @EnvironmentObject var hub: Hub
    let entry: Entry
    @HubState private var hover = false
    var body: some View {
        Button {
            hub.panel = .entry(entry.id)
        } label: {
            HStack(spacing: 11) {
                if let id = entry.appID {
                    AppGlyph(app: AppCatalog.shared.get(id), size: 36)
                } else {
                    Glyph(name: entry.kind.icon, color: entry.kind.color, size: 34)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(
                        .middle)
                    HStack(spacing: 6) {
                        Text(entry.appID.map { AppCatalog.shared.get($0).name } ?? entry.kind.title).lineLimit(
                            1)
                        Text("·")
                        Text(entry.created.formatted(.dateTime.month(.twoDigits).day().hour().minute()))
                    }.font(.system(size: 11)).foregroundStyle(Ink.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(entry.routeLabel).font(.system(size: 12)).foregroundStyle(Ink.muted).frame(
                    width: 116, alignment: .leading
                ).lineLimit(1)
                Chip(label: entry.stage.title, color: entry.stage.color)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(
                    Ink.faint)
            }.padding(.vertical, 12).padding(.horizontal, 6).background(
                hover ? Ink.blue.opacity(0.05) : Color.clear, in: RoundedRectangle(cornerRadius: 8)
            ).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
    }
}
