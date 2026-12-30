import SwiftUI

extension Hub {
    func rules(for id: String?) -> [Rule] {
        guard let id else { return settings.rules }
        return settings.rules.filter { rule in
            if let source = rule.appID { return source == id }
            return (rule.kind == .app && settings.apps.contains(id))
                || (rule.kind == .notification && settings.notices.contains(id))
        }
    }
    func isListening(_ rule: Rule) -> Bool {
        guard sourcesOn.contains(rule.kind) else { return false }
        guard let id = rule.appID else { return true }
        if settings.isPaused(id) { return false }
        switch rule.kind {
        case .notification: return settings.notices.contains(id)
        case .app: return rule.moment.map { settings.captures($0, for: id) } ?? settings.apps.contains(id)
        default: return true
        }
    }
    func newRule(for id: String?) {
        guard let id else {
            panel = .rule(Rule())
            return
        }
        let special: [Kind] = [.file, .calendar, .boss]
        if let kind = special.first(where: { AppID.source($0) == id && sourcesOn.contains($0) }) {
            panel = .rule(Rule(kind: kind))
        } else {
            panel = .rule(Rule(kind: settings.notices.contains(id) ? .notification : .app, sourceApp: id))
        }
    }
}

struct RuleList: View {
    @EnvironmentObject var hub: Hub
    @HubState private var deleting: Rule?
    var body: some View {
        let list = hub.rules(for: hub.selectedApp)
        VStack(alignment: .leading, spacing: 15) {
            if list.isEmpty {
                EmptyBlock(
                    icon: "arrow.triangle.branch", title: "还没有处理规则",
                    subtitle: "普通事件默认留在本机。可以让 Agent 准备规则，或从模板开始。")
                if hub.selectedApp == nil {
                    HStack {
                        Spacer()
                        SoftButton("导入规则", "square.and.arrow.down", action: hub.importRules)
                        SoftButton("从模板创建", "square.grid.2x2") { hub.panel = .templates }
                        Spacer()
                    }
                }
            } else {
                Hint("按顺序使用第一条匹配的规则。未匹配的普通事件只在本机记录。")
                Tile(0) {
                    VStack(spacing: 0) {
                        ForEach(list) { r in
                            if r.id != list.first?.id { Hairline().padding(.leading, 17) }
                            HStack(spacing: 12) {
                                let i = hub.settings.rules.firstIndex(where: { $0.id == r.id }) ?? 0
                                let id = r.appID
                                if let id {
                                    AppGlyph(app: AppCatalog.shared.get(id), size: 36)
                                } else {
                                    Glyph(name: r.kind.icon, color: r.kind.color)
                                }
                                ListButton(title: "编辑 " + r.name) {
                                    hub.panel = .rule(r)
                                } content: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 6) {
                                            Text(r.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                            if !hub.isListening(r) { Chip(label: "未接收", color: Ink.amber) }
                                            if !hub.available(r.target) { Chip(label: "未连接", color: Ink.red) }
                                        }
                                        Text(description(r)).font(.system(size: 12)).foregroundStyle(Ink.muted)
                                            .lineLimit(2)
                                    }.padding(.vertical, 7).padding(.horizontal, 5)
                                }
                                SwitchButton(r.enabled, "启用 " + r.name) { value in
                                    if value && !r.requiresDecision && r.target.agent {
                                        var copy = r
                                        copy.enabled = true
                                        hub.panel = .rule(copy)
                                        return
                                    }
                                    hub.change { s in
                                        if let j = s.rules.firstIndex(where: { $0.id == r.id }) {
                                            s.rules[j].enabled = value
                                        }
                                    }
                                }
                                Menu {
                                    Button("编辑规则") { hub.panel = .rule(r) }
                                    if hub.selectedApp == nil {
                                        Button("上移") { hub.move(r.id, -1) }.disabled(i == 0)
                                        Button("下移") { hub.move(r.id, 1) }.disabled(
                                            i + 1 == hub.settings.rules.count)
                                    }
                                    Divider()
                                    Button("删除规则", role: .destructive) { deleting = r }
                                } label: {
                                    Image(systemName: "ellipsis.circle").font(.system(size: 16))
                                }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .accessibilityLabel("操作 " + r.name)
                            }.padding(.vertical, 9).padding(.horizontal, 16)
                        }
                    }
                }
                if hub.selectedApp != nil { Hint("通用规则也会影响其他 App。可在「设置 → 处理规则」调整全部规则的优先级。") }
            }
        }.alert("删除这条规则？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { if let r = deleting { hub.removeRule(r.id) } }
        } message: {
            Text("已有事件和待确认请求会保留。")
        }
    }
    func description(_ rule: Rule) -> String {
        let title =
            rule.appID.map { AppCatalog.shared.get($0).name + " · " }
            ?? ([.app, .notification].contains(rule.kind) ? "全部 App · " : "")
        let event = rule.moment.map { $0.label + " App" } ?? rule.kind.title
        return title + event + " → " + rule.target.name + (rule.requiresDecision ? " · 逐条确认" : " · 自动")
    }
}
struct TemplateOption: View {
    @EnvironmentObject var hub: Hub
    let rule: Rule
    var body: some View {
        OptionRow(
            rule.name, "\(rule.kind.title)  →  \(rule.target.name)", icon: rule.kind.icon, tint: rule.kind.color
        ) {
            SoftButton("使用模板", "plus", small: true) {
                var copy = rule
                copy.id = UUID()
                hub.panel = .rule(copy)
            }
        }
    }
}
struct Templates: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHead(title: "工作流模板")
            Hint("选择模板，检查适用的 App 和处理方式。保存规则不会开启事件。")
            ForEach(Rule.templates) { rule in
                Hairline()
                TemplateOption(rule: rule)
            }
        }.frame(width: 505).shell()
    }
}
struct RuleEditor: View {
    @EnvironmentObject var hub: Hub
    @HubState var rule: Rule
    @HubState private var sample = ""
    @HubState private var consent = false
    var scopeIDs: [String] {
        if let id = hub.selectedApp, !existing { return [id] }
        var list = hub.appIDs
        if let current = rule.sourceApp, !list.contains(current) { list.append(current) }
        return list
    }
    var existing: Bool { hub.settings.rules.contains { $0.id == rule.id } }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            PanelHead(title: existing ? "编辑规则" : "新建规则")
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    field("规则名称") {
                        TextField("例如，新文件归类", text: $rule.name).boxInput()
                    }
                    HStack {
                        field("事件类型") {
                            Picker(
                                "类型",
                                selection: Binding(
                                    get: { rule.kind },
                                    set: { newKind in
                                        let app = rule.appID ?? hub.selectedApp
                                        rule.moment = nil
                                        rule.sourceApp = [.app, .notification].contains(newKind) ? app : nil
                                        rule.kind = newKind
                                    })
                            ) {
                                ForEach(
                                    Kind.allCases.filter { kind in
                                        guard kind.configurable else { return false }
                                        if let id = hub.selectedApp, !existing {
                                            return [.app, .notification].contains(kind)
                                                || AppID.source(kind) == id
                                        }
                                        return true
                                    }
                                ) { source in
                                    Text(source.title).tag(source)
                                }
                            }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Image(systemName: "arrow.right").foregroundStyle(Ink.muted).padding(.top, 19)
                        field("交给谁处理") {
                            Picker("目标", selection: $rule.target) {
                                ForEach(Destination.allCases) { target in Text(target.name).tag(target) }
                            }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if [.app, .notification].contains(rule.kind) {
                        HStack {
                            field("适用 App") {
                                Picker("适用 App", selection: $rule.sourceApp) {
                                    if hub.selectedApp == nil || existing {
                                        Text("全部已选 App").tag(nil as String?)
                                    }
                                    ForEach(scopeIDs, id: \.self) { id in
                                        Text(AppCatalog.shared.get(id).name).tag(id as String?)
                                    }
                                }.labelsHidden()
                            }
                            if rule.kind == .app {
                                field("发生时机") {
                                    Picker("发生时机", selection: $rule.moment) {
                                        Text("打开和退出").tag(nil as AppMoment?)
                                        ForEach(AppMoment.allCases) { moment in
                                            Text(moment.label).tag(moment as AppMoment?)
                                        }
                                    }.labelsHidden()
                                }
                            }
                        }
                    }
                    if !hub.isListening(rule) || !hub.available(rule.target) {
                        Hint("这条规则还缺少来源或连接。可到对应 App 开启事件，或到「设置 → Agent 与通知」配置目标。")
                    }
                    field("标题或详情包含") {
                        TextField("可选，留空匹配该来源的所有事件", text: $rule.contains).boxInput()
                    }
                    if rule.target.agent {
                        field("交给 Agent 的任务要求") {
                            TextEditor(text: $rule.task).font(.system(size: 13)).scrollContentBackground(
                                .hidden
                            ).padding(8).frame(height: 77)
                                .background(Ink.base, in: RoundedRectangle(cornerRadius: 9))
                            Hint("会同时提供事件的标题与详情。仅生成文字，请勿填入密钥或账号。")
                        }
                    }
                    HStack {
                        Text("逐条确认").fontWeight(.medium)
                        Spacer()
                        SwitchButton(rule.requiresDecision, "逐条确认") { rule.ask = $0 }.disabled(!rule.canAuto)
                    }
                    if !rule.canAuto { Hint("这类任务将在每次派发前向你展示内容并等待确认。") }
                    if rule.target.agent && !rule.requiresDecision {
                        Hint("仅适合可信来源。可能消耗账号额度。所有自动规则合计每分钟最多 3 条、每 24 小时最多 20 条，超出后逐条确认。")
                    }
                    field("匹配预览 · 不派发") {
                        TextField("输入一个模拟标题", text: $sample).boxInput()
                        if !sample.clean.isEmpty {
                            let outcome = preview()
                            Text(outcome).font(.system(size: 12)).foregroundStyle(Ink.blue)
                        }
                    }
                }.padding(.trailing, 6)
            }
            Hairline()
            HStack {
                SwitchButton(rule.enabled, "启用规则") { rule.enabled = $0 }
                Text("启用规则").font(.system(size: 13))
                Spacer()
                SoftButton("取消") { hub.panel = nil }
                SoftButton("保存规则", primary: true) {
                    if rule.enabled && !rule.requiresDecision && rule.target.agent {
                        consent = true
                    } else {
                        save()
                    }
                }.disabled(
                    !rule.valid
                        || (rule.enabled && !rule.requiresDecision && rule.target.agent
                            && !hub.available(rule.target))
                )
            }
        }.frame(width: 505, height: 546).shell()
            .alert("允许自动发送并使用账号额度？", isPresented: $consent) {
                Button("取消", role: .cancel) {}
                Button("启用自动处理") { save() }
            } message: {
                Text(
                    "「\(rule.kind.title)」的匹配内容会通过 \(rule.target.name) 发往模型，包括标题、详情与任务要求。请仅选择可信来源，切换账号前请先停用规则。每分钟最多自动提交 3 条，每 24 小时最多 20 条，超出后逐条确认。"
                )
            }
    }
    func preview() -> String {
        var list = hub.settings.rules
        if let i = list.firstIndex(where: { $0.id == rule.id }) { list[i] = rule } else { list.append(rule) }
        var copy = rule
        if copy.name.clean.isEmpty { copy.name = "当前规则" }
        if copy.task.clean.isEmpty { copy.task = "预览" }
        if let i = list.firstIndex(where: { $0.id == rule.id }) { list[i] = copy }
        let title = (copy.moment?.prefix ?? "") + sample
        let signal = Signal(kind: copy.kind, key: "test", title: title, detail: copy.sourceApp ?? "")
        guard let match = list.first(where: { $0.matches(signal) }) else { return "没有启用的规则命中，仅在本机记录。" }
        return "将命中「\(match.name)」→ \(match.target.name) · " + (match.requiresDecision ? "等待确认" : "自动处理")
    }
    func save() {
        var r = rule
        r.name = r.name.clean
        r.contains = r.contains.clean
        if !r.canAuto { r.ask = true }
        if !r.target.agent { r.task = "" }
        r.automaticProfile =
            r.enabled && r.target.agent && !r.requiresDecision ? hub.settings.profile(r.target) : nil
        hub.editRule(r)
    }
    func field<T: View>(_ label: String, @ViewBuilder _ body: () -> T) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.system(size: 13, weight: .medium))
            body()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
