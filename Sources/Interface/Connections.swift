import SwiftUI

struct ConnectorList: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionTitle(name: "Agent")
            Tile {
                VStack(spacing: 15) {
                    cli(.codex)
                    Hairline()
                    cli(.harness)
                    Hairline()
                    OptionRow(
                        "DeepSeek 官方 API", "用自己的 API Key 请求文本回复，可能按量计费。当前模型为 \(hub.settings.model)。",
                        icon: "sparkles", tint: Ink.blue
                    ) {
                        Chip(
                            label: hub.available(.deepSeek) ? "密钥已保存" : "可选",
                            color: hub.available(.deepSeek) ? Ink.mint : Ink.muted)
                        SoftButton("配置", small: true) { hub.panel = .credentials(.deepSeek) }
                    }
                }
            }
            Hint("本机命令行会在独立临时目录以只读参数接收事件，仍可能调用云端模型或使用其账号额度。检测只运行帮助命令。")
            SectionTitle(name: "通知渠道")
            Tile {
                OptionRow(
                    "向外投递事件",
                    hub.settings.channelID.isEmpty
                        ? "可选自定义 Webhook、飞书或钉钉机器人。先配置，再为来源创建规则。"
                        : hub.settings.channel.name + " · " + hub.settings.channelHost + "。发送前逐条确认。",
                    icon: "paperplane"
                ) {
                    SoftButton("配置渠道", small: true) { hub.panel = .credentials(.outbound) }
                }
            }
        }
    }
    func cli(_ t: Destination) -> some View {
        let detected = hub.agents[t] != nil
        return OptionRow(
            t.name,
            hub.diagnostics[t]
                ?? (detected
                    ? (t == .codex
                        ? "使用本机 Codex 登录。隔离全局指令，发起临时只读文本任务。"
                        : "需要先在 Harness 登录 DeepSeek。固定使用 DeepSeek 账号，不跟随桌面端的其他模型。")
                    : "未找到可执行文件，请安装原应用或受支持的 CLI。"),
            icon: t.icon, tint: t == .codex ? Ink.purple : Ink.blue
        ) {
            Chip(label: detected ? "已检测 CLI" : "未找到", color: detected ? Ink.mint : Ink.muted)
            SoftButton("检测接口", small: true) { hub.detect(t) }.disabled(
                !detected || hub.diagnostics[t] == "正在检测…")
        }
    }
}
struct CredentialEditor: View {
    @EnvironmentObject var hub: Hub
    let target: Destination
    @HubState var channel: Channel
    @HubState var model: String
    @HubState private var secret = ""
    @HubState private var message = ""
    @HubState private var remove = false
    init(target: Destination, settings: Settings) {
        self.target = target
        _channel = State(initialValue: settings.channel)
        _model = State(initialValue: settings.model)
    }
    var api: Bool { target == .deepSeek }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHead(title: api ? "DeepSeek 官方 API" : "通知渠道")
            Hint("敏感信息只保存到这台 Mac 的登录钥匙串，不随规则导出。修改目标连接后，旧的待审批请求不会自动转发。")
            if api {
                Text("模型名称").fontWeight(.medium)
                TextField("deepseek-flash", text: $model).boxInput()
                Hint("请求发送至 api.deepseek.com，使用文本对话接口。模型和额度以你的账号为准。")
                Text("API Key").fontWeight(.medium)
                SecureField(hub.available(.deepSeek) ? "已保存，留空保留原值" : "输入 DeepSeek API Key", text: $secret)
                    .boxInput()
            } else {
                Picker("接收方式", selection: $channel) {
                    ForEach(Channel.allCases) { c in Text(c.name).tag(c) }
                }.pickerStyle(.segmented).labelsHidden()
                Hint(
                    channel == .webhook
                        ? "发送 JSON 事件到配置的 HTTPS 接口或本机回环地址。不会跟随重定向。"
                        : "支持文本消息 Webhook。请使用能接收普通文本的机器人地址，暂不支持额外签名验证。")
                SecureField("完整 Webhook 地址（再次保存需重新填写）", text: $secret).boxInput()
            }
            if !message.isEmpty { Text(message).font(.system(size: 12)).foregroundStyle(Ink.red) }
            HStack {
                if hub.available(target) { SoftButton("移除连接", destructive: true) { remove = true } }
                Spacer()
                SoftButton("取消") { hub.panel = nil }
                SoftButton("保存到钥匙串", primary: true) { save(false) }
            }
        }.frame(width: 490).shell()
            .alert("从钥匙串移除此连接？", isPresented: $remove) {
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { save(true) }
            }
    }
    func save(_ deleting: Bool) {
        do {
            try hub.manageSecret(target, secret: secret, model: model, channel: channel, remove: deleting)
            secret = ""
            hub.panel = nil
            hub.tell(deleting ? "已移除连接。" : "已保存。没有向目标发送测试消息。")
        } catch { message = error.localizedDescription }
    }
}

struct SettingsPage: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            Tile(0) {
                VStack(spacing: 0) {
                    row(.connections, "person.2")
                    Hairline().padding(.leading, 50)
                    row(.rules, "arrow.triangle.branch")
                    Hairline().padding(.leading, 50)
                    row(.advanced, "internaldrive")
                }
            }
            Tile(0) {
                VStack(spacing: 0) {
                    EventOption("接收新事件", "暂停后，已发出的任务和外部服务仍会继续。", enabled: !hub.settings.paused) { _ in
                        hub.togglePaused()
                    }
                    Hairline().padding(.leading, 18)
                    EventOption(.login, enabled: hub.login, update: hub.loginAtStart)
                    Hairline().padding(.leading, 18)
                    EventOption(.confirmation, enabled: hub.settings.notify, update: hub.requestNotices)
                }
            }
            SectionTitle(name: "其他来源")
            Tile(0) {
                VStack(spacing: 0) {
                    EventOption(.wake, enabled: hub.settings.wake) { on in hub.change { $0.wake = on } }
                    Hairline().padding(.leading, 18)
                    ListButton(title: "本机 Webhook") {
                        hub.panel = .receiver
                    } content: {
                        HStack {
                            Text("本机 Webhook").font(.system(size: 14, weight: .medium))
                            Spacer()
                            Text(hub.settings.listen ? (hub.receiver.running ? "已开启" : "未运行") : "未开启")
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                            Chevron()
                        }.padding(.horizontal, 18).frame(height: 53)
                    }
                }
            }
            HStack {
                Text("Mac 事件中心 \(hubVersion)").foregroundStyle(Ink.faint)
                Spacer()
                Button("运行本机演练", action: hub.demo).buttonStyle(.link).disabled(hub.settings.paused)
            }.font(.system(size: 12)).padding(.horizontal, 3)
        }
    }
    func row(_ page: Page, _ icon: String) -> some View {
        ListButton(title: page.label) {
            hub.go(page)
        } content: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 15)).foregroundStyle(Ink.muted).frame(width: 20)
                Text(page.label).font(.system(size: 14, weight: .medium))
                    .settingHelp(page == .rules ? .rules : nil)
                Spacer()
                Chevron()
            }.padding(.horizontal, 18).frame(height: 52)
        }
    }
}

struct AdvancedSettings: View {
    @EnvironmentObject var hub: Hub
    @HubState private var clear = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionTitle(name: "本机数据")
            Tile {
                VStack(spacing: 12) {
                    OptionRow("历史记录保留时间", "事件标题、任务要求和回复在本机保存。清理时跳过等待中和运行中的请求。") {
                        Picker(
                            "保留天数",
                            selection: Binding(
                                get: { hub.settings.historyDays },
                                set: { v in hub.change { $0.historyDays = v } })
                        ) {
                            ForEach([1, 7, 30, 90], id: \.self) { n in Text("\(n) 天").tag(n) }
                        }.labelsHidden().frame(width: 110)
                    }
                    Hairline()
                    OptionRow("事件库与隐私", "清理不会删除规则、配置、外部服务记录或原应用的历史。") {
                        SoftButton("数据说明", small: true) { hub.panel = .info }
                        SoftButton("打开目录", small: true, action: hub.revealData)
                        SoftButton("清理记录", small: true, destructive: true) { clear = true }
                    }
                }
            }
            SectionTitle(name: "诊断")
            Tile {
                VStack(alignment: .leading, spacing: 14) {
                    info("事件库", "本机 SQLite · \(hub.items.count) 条已载入")
                    info("Codex 接入", hub.hookState.rawValue)
                    info("入站 Webhook", hub.receiver.running ? "127.0.0.1:\(hub.receiver.boundPort)" : "已关闭")
                    if hub.settings.syncBoss && hub.legacyState.bossInstalled {
                        info(
                            hub.ownsFriday ? "BOSS 直聘" : "BOSS 来信",
                            hub.legacyState.bossOnline ? (hub.legacyState.bossPage ? "在线" : "检查消息页") : "离线")
                        info("BOSS 主处理", hub.legacyState.owner)
                    }
                    if hub.settings.syncFriday && hub.legacyState.installedHook {
                        info("Friday 审批", hub.legacyState.fridayOnline ? "在线" : "离线")
                        if let d = hub.legacyState.lease {
                            info("Friday 订阅到期", d.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    ForEach([Destination.codex, .harness]) { t in
                        info(t.name, hub.agents[t]?.binary.path ?? "未检测到")
                    }
                    Hairline()
                    info("Mac 事件中心", "v\(hubVersion) · macOS 14+")
                }
            }
        }.alert("清理已结束的本机记录？", isPresented: $clear) {
            Button("取消", role: .cancel) {}
            Button("确认清理", role: .destructive, action: hub.clear)
        } message: {
            Text("这会清除本应用的历史内容，保留等待中、排队中和执行中的请求。为防止重复处理，会保留 7 天去重摘要。")
        }
    }
    func info(_ title: String, _ val: String) -> some View {
        HStack(alignment: .top) {
            Text(title).fontWeight(.medium).frame(width: 130, alignment: .leading)
            Text(val).foregroundStyle(Ink.muted).textSelection(.enabled)
        }.font(.system(size: 13))
    }
}
struct PrivacyInfo: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHead(title: "数据与授权范围")
            OptionRow(
                "只保存在本机", "收件箱保存标题、必要详情、任务要求、处理记录和结果，SQLite 数据库未额外加密。系统账号下有读取权限的程序可能访问这些内容。",
                icon: "internaldrive"
            ) { EmptyView() }
            Hairline()
            OptionRow(
                "使用外部服务前", "任务通过本机 CLI 或 API 发给你的 Agent。只读模式限制本机写入，工具可能联网或使用已有账号配置。请确认可分享这些内容。",
                icon: "network", tint: Ink.amber
            ) { EmptyView() }
            Hairline()
            OptionRow(
                "Friday 与手机审批",
                hub.ownsFriday
                    ? "仅向 Friday 发送来信编号和可核对的审批请求。已配对的独立校验器在本机核对回复，事件中心不读「信息」数据库。"
                    : "同步原通道的来信编号和审批状态。独立校验器在本机核对回复，事件中心不读「信息」数据库。", icon: "message",
                tint: Ink.mint
            ) { EmptyView() }
            Hairline()
            Hint("不导入陌生人提供的自动指令。规则文件中不包含密钥，手动写入任务文字的私人内容仍会随文件导出。")
        }.frame(width: 515).shell()
    }
}
