import SwiftUI

struct EventList: View {
    @EnvironmentObject var hub: Hub
    let approvals: Bool
    var rows: [Entry] {
        let term = hub.search.clean
        let list = approvals ? hub.approvals : hub.items
        let matches = list.filter { e in
            (hub.historyApp == nil || hub.historyApp == e.appID)
                && (hub.filter == nil || hub.filter == e.kind)
                && (hub.statusFilter == nil || hub.statusFilter == e.stage)
                && (term.isEmpty
                    || [
                        e.title, e.detail, e.ruleName, e.id.uuidString, e.routeLabel, e.kind.title,
                        e.appID.map { AppCatalog.shared.get($0).name } ?? "",
                    ].joined(separator: " ")
                        .localizedCaseInsensitiveContains(term))
        }
        if approvals {
            return matches.filter { [.waiting, .relayed].contains($0.stage) }
                + matches.filter { ![.waiting, .relayed].contains($0.stage) }
        }
        return matches
    }
    var sources: [String] {
        var seen = Set<String>()
        return (hub.appIDs + hub.items.compactMap(\.appID)).filter { seen.insert($0).inserted }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.faint)
                    TextField("搜索记录", text: $hub.search).textFieldStyle(.plain)
                    if !hub.search.isEmpty {
                        Button {
                            hub.search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain).accessibilityLabel("清空搜索")
                    }
                }.padding(.horizontal, 12).frame(height: 34).background(
                    Ink.paper, in: RoundedRectangle(cornerRadius: 9)
                ).overlay(RoundedRectangle(cornerRadius: 9).stroke(Ink.stroke))
                if hub.selectedApp == nil {
                    Picker("App", selection: $hub.historyApp) {
                        Text("全部 App").tag(nil as String?)
                        ForEach(sources, id: \.self) { id in
                            Text(AppCatalog.shared.get(id).name).tag(id as String?)
                        }
                    }.labelsHidden().frame(width: 133)
                }
                Menu {
                    Picker("事件类型", selection: $hub.filter) {
                        Text("全部类型").tag(nil as Kind?)
                        ForEach(Kind.allCases) { k in Text(k.title).tag(k as Kind?) }
                    }
                    Picker("状态", selection: $hub.statusFilter) {
                        Text("全部状态").tag(nil as Stage?)
                        ForEach(Stage.allCases) { k in Text(k.title).tag(k as Stage?) }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 17))
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("筛选")
            }
            if hub.filter != nil || hub.statusFilter != nil {
                HStack {
                    if let kind = hub.filter { Chip(label: kind.title) }
                    if let stage = hub.statusFilter { Chip(label: stage.title) }
                    Button("清除筛选") {
                        hub.filter = nil
                        hub.statusFilter = nil
                    }.buttonStyle(.link)
                }
            }
            let entries = rows
            if entries.isEmpty {
                EmptyBlock(icon: "clock", title: "暂无记录", subtitle: "这里会显示收到的事件及处理结果。")
            } else {
                Tile(12) {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { e in
                            if e.id != entries.first?.id { Hairline().padding(.leading, 54) }
                            EventRow(entry: e)
                        }
                    }
                }
            }
            if hub.items.count >= hub.loadingLimit {
                SoftButton("载入更早记录", action: hub.loadMore)
            }
        }
    }
}
struct EventDetail: View {
    @EnvironmentObject var hub: Hub
    let id: UUID
    @HubState private var showDecision = false
    @HubState private var expand = false
    @HubState private var trace = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHead(title: "事件详情")
            if let e = hub.items.first(where: { $0.id == id }) {
                HStack {
                    if let id = e.appID {
                        AppGlyph(app: AppCatalog.shared.get(id), size: 42)
                    } else {
                        Glyph(name: e.kind.icon, color: e.kind.color, size: 40)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(e.title).font(.system(size: 15, weight: .semibold)).lineLimit(3).textSelection(
                            .enabled)
                        Hint(
                            (e.appID.map { AppCatalog.shared.get($0).name + " · " } ?? "") + e.kind.title
                                + "  ·  " + e.created.formatted(date: .abbreviated, time: .standard))
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Chip(label: e.stage.title, color: e.stage.color)
                }
                Hairline()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if e.title.count > 55 { meta("完整标题", e.title) }
                        meta("处理方式", e.ruleName + "  →  " + e.routeLabel)
                        if !e.detail.isEmpty { meta("接收内容", e.detail) }
                        if e.stage == .waiting {
                            if e.kind == .confirmation {
                                meta("请求范围", "由持有本机令牌的程序提交，身份未经单独核验。你的决定可供它查询。请仅确认自己发起的普通流程。")
                            } else if e.kind == .codex {
                                meta("请求范围", "只回答上面这条原始权限请求，允许一次不会授予长期权限。")
                            } else if e.target.agent {
                                meta("任务要求", e.task)
                                meta("将发送至", destination(e))
                                DisclosureGroup("查看发送给模型的全文", isExpanded: $expand) {
                                    Text(e.prompt).font(.system(size: 12, design: .monospaced)).textSelection(
                                        .enabled
                                    ).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                                }.font(.system(size: 13))
                            } else if e.target == .outbound {
                                meta("将发送至", destination(e))
                                meta("发送范围", "事件类型、标题和接收内容。自定义 Webhook 还包含事件编号。")
                            }
                            if let d = e.expires {
                                let seconds = max(
                                    0, Int(d.timeIntervalSince(max(hub.clock, Date())).rounded(.up)))
                                meta(
                                    "剩余时间",
                                    seconds >= 3600
                                        ? "截至 " + d.formatted(date: .abbreviated, time: .shortened)
                                        : "\(seconds/60) 分 \(seconds%60) 秒")
                            }
                        }
                        if !e.result.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("处理结果").fontWeight(.semibold)
                                    Spacer()
                                    SoftButton("复制", "doc.on.doc", small: true) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(e.result, forType: .string)
                                    }
                                }
                                Text(e.result).font(.system(size: 13)).lineSpacing(4).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(13).background(
                                Ink.base, in: RoundedRectangle(cornerRadius: 10))
                        }
                        Hairline()
                        DisclosureGroup("编号与处理时间线", isExpanded: $trace) {
                            VStack(alignment: .leading, spacing: 11) {
                                meta("事件编号", e.id.uuidString)
                                if let parent = e.parent { meta("来源编号", parent.uuidString) }
                                ForEach(Array(e.log.enumerated()), id: \.offset) { _, step in
                                    HStack(alignment: .top, spacing: 11) {
                                        StateDot(color: Ink.blue).padding(.top, 5)
                                        Text(step.time.formatted(date: .omitted, time: .standard))
                                            .monospacedDigit()
                                            .foregroundStyle(Ink.muted)
                                        Text(step.text).fixedSize(horizontal: false, vertical: true)
                                    }.font(.system(size: 12))
                                }
                            }.padding(.top, 7).frame(maxWidth: .infinity, alignment: .leading)
                        }.font(.system(size: 13))
                    }.padding(.trailing, 8).frame(maxWidth: .infinity, alignment: .leading)
                }
                Hairline()
                HStack(spacing: 10) {
                    if e.stage == .waiting {
                        if !hub.available(e.target) {
                            Hint("目标未配置，请先设置连接。")
                        } else if hub.settings.paused {
                            Hint("已暂停，恢复后可确认。")
                        } else {
                            Hint(e.action)
                        }
                        Spacer()
                        SoftButton("拒绝", destructive: true) { hub.decision(e, false) }
                        if e.profile != hub.settings.profile(e.target) && hub.available(e.target) {
                            SoftButton("重新核对目标", primary: true) {
                                showDecision = false
                                hub.review(e)
                            }.disabled(hub.settings.paused)
                        } else {
                            SoftButton(e.kind == .demo ? "确认演练" : "同意一次", "checkmark", primary: true) {
                                if e.kind == .demo
                                    || (e.target == .inbox && ![.codex, .confirmation].contains(e.kind))
                                {
                                    hub.decision(e, true)
                                } else {
                                    showDecision = true
                                }
                            }.disabled(
                                hub.settings.paused || !hub.available(e.target)
                                    || e.profile != hub.settings.profile(e.target)
                                    || (e.expires ?? .distantPast) <= Date())
                        }
                    } else {
                        if e.kind.configurable && e.parent == nil && !e.stage.live
                            && ![.denied, .uncertain].contains(e.stage)
                        {
                            SoftButton(e.kind == .boss ? "准备回复草稿" : "手动处理", "arrow.triangle.branch") {
                                hub.panel = .follow(e)
                            }.disabled(hub.settings.paused)
                        }
                        if e.stage == .queued { SoftButton("取消排队", destructive: true) { hub.cancel(e) } }
                        if e.kind == .friday { SoftButton("打开信息", "message", action: hub.revealChat) }
                        if e.stage == .failed && e.retries < 3 {
                            SoftButton("重新审批", "arrow.clockwise") { hub.retry(e) }
                        }
                        if e.stage == .uncertain { Hint("请先核对原服务，结果不明时不会自动重发。") }
                        Spacer()
                        SoftButton("完成", primary: true) { hub.panel = nil }
                    }
                }
                .alert("仅允许本次操作？", isPresented: $showDecision) {
                    Button("取消", role: .cancel) {}
                    Button("同意一次") { hub.decision(e, true) }
                } message: {
                    Text(
                        e.kind == .confirmation
                            ? "本机程序可能依据本次选择继续执行。请核对「\(e.title)」和详情，不要用此通道授权敏感操作。"
                            : e.kind == .codex ? e.detail : "将把上方预览内容交给 \(destination(e))。请确认内容及接收方，服务可能计费。")
                }
            } else {
                EmptyBlock(icon: "tray", title: "记录不可用", subtitle: "这条记录已被清理。")
            }
        }.frame(width: 555, height: 476).shell()
    }
    func destination(_ e: Entry) -> String {
        guard e.profile == hub.settings.profile(e.target) else { return "连接已变化。请重新核对目标，之后仍需单独确认。" }
        switch e.target {
        case .deepSeek: return "DeepSeek 官方 API · " + hub.settings.model
        case .codex: return "Codex · 本机 CLI，通过本机登录调用云端模型。"
        case .harness: return "DeepSeek Harness · DeepSeek 账号 · deepseek-flash"
        case .outbound: return hub.settings.channel.name + " · " + hub.settings.channelHost
        case .inbox: return "仅本机"
        }
    }
    func meta(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(title).font(.system(size: 12)).foregroundStyle(Ink.muted).frame(width: 71, alignment: .leading)
            Text(value).font(.system(size: 13)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
