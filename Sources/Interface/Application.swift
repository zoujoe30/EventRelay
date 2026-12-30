import AppKit
import SwiftUI
import UserNotifications

#if !HUB_TEST
    @main
    struct MacEventHubMain {
        @MainActor static func main() {
            _ = umask(0o077)
            signal(SIGPIPE, SIG_IGN)
            if CommandLine.arguments.dropFirst().first == "--codex-hook" {
                LocalIPC.main()
                return
            }
            let args = Array(CommandLine.arguments.dropFirst())
            if args.first == "--agent-help" {
                print(AppPlan.help)
                return
            }
            if args.first == "--check-plan" {
                do {
                    guard args.count == 2 else { throw Issue.message("Usage: --check-plan FILE.eventhub") }
                    _ = try AppPlan.read(URL(fileURLWithPath: args[1]))
                    print("Valid MacEventHub.app.v1 · no changes applied")
                    return
                } catch {
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                    exit(2)
                }
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            #if PERSONAL_FRIDAY
                if args.contains("--friday-check") {
                    let check = FridayPreflight()
                    app.delegate = check
                    withExtendedLifetime(check) { app.run() }
                    return
                }
                if args.contains("--friday-compare") {
                    let observer = BossComparisonSession()
                    app.delegate = observer
                    withExtendedLifetime(observer) { app.run() }
                    return
                }
            #endif
            let delegate = HubApp()
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        }
    }
#endif

@MainActor
final class HubApp: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate,
    UNUserNotificationCenterDelegate
{
    private var hub: Hub!
    private var window: NSWindow?
    private var item: NSStatusItem?
    private var userResized = false
    private var opening: [URL]?
    private var lock: Int32 = -1
    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            #if UI_AUDIT
                guard let dir = ProcessInfo.processInfo.environment["HUB_TEST_HOME"] else {
                    NSApp.terminate(nil)
                    return
                }
                let base = URL(fileURLWithPath: dir).appendingPathComponent("Data")
            #else
                let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                    "Library/Application Support/MacEventHub")
            #endif
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard (try? base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                throw Issue.message("数据目录异常，已停止启动。")
            }
            lock = open(
                base.appendingPathComponent("instance.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
                0o600)
            guard lock >= 0 else { throw Issue.message("无法锁定事件库。") }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                let pid = ProcessInfo.processInfo.processIdentifier
                NSRunningApplication.runningApplications(withBundleIdentifier: hubBundleID).first(where: {
                    $0.processIdentifier != pid
                })?.activate()
                NSApp.terminate(nil)
                return
            }
            let j = try Journal(at: base)
            #if UI_AUDIT
                hub = try Hub(
                    journal: j, isolated: true, compatibility: Compatibility(support: base),
                    installer: HookInstaller(home: base))
            #else
                hub = try Hub(journal: j)
            #endif
            hub.menuUpdate = { [weak self] in self?.updateMenu() }
            hub.resizeOnNavigation = { [weak self] in
                DispatchQueue.main.async { self?.resizeForPage() }
            }
            UNUserNotificationCenter.current().delegate = self
            configureMenu()
            let login =
                NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAEPropData)?
                .enumCodeValue == keyAELaunchedAsLogInItem
            hub.start(loginLaunch: login)
            updateMenu()
            if let urls = opening {
                opening = nil
                review(urls)
            } else if !login && !CommandLine.arguments.contains("--background") {
                show()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Mac 事件中心未能启动"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard hub != nil else {
            opening = (opening ?? []) + urls
            return
        }
        review(urls)
    }
    private func review(_ urls: [URL]) {
        guard hub.panel == nil, window?.attachedSheet == nil else {
            hub.error = "请先完成当前操作，再打开方案。"
            return
        }
        hub.work {
            guard urls.count == 1, let url = urls.first else { throw Issue.message("请一次打开一份方案。") }
            let plan = try AppPlan.read(url)
            hub.panel = .plan(plan)
        }
        show()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let h = hub, h.activeCount > 0 {
            let a = NSAlert()
            a.messageText = "仍有任务在处理"
            a.informativeText = "退出后将无法接收正在执行的结果。再次启动时会标记为待核实，不会自动重发。"
            a.addButton(withTitle: "继续运行")
            a.addButton(withTitle: "退出")
            return a.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ note: Notification) {
        hub?.stop()
        if lock >= 0 {
            close(lock)
            lock = -1
        }
    }
    func configureMenu() {
        let bar = NSMenu()
        let first = NSMenuItem()
        first.submenu = NSMenu()
        first.submenu?.addItem(
            withTitle: "退出 Mac 事件中心", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        bar.addItem(first)
        let edit = NSMenuItem()
        edit.submenu = NSMenu(title: "编辑")
        for (name, key, action) in [
            ("撤销", "z", "undo:"), ("剪切", "x", "cut:"), ("拷贝", "c", "copy:"), ("粘贴", "v", "paste:"),
            ("全选", "a", "selectAll:"),
        ] {
            edit.submenu?.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        bar.addItem(edit)
        let win = NSMenuItem()
        win.submenu = NSMenu(title: "窗口")
        win.submenu?.addItem(
            withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        bar.addItem(win)
        NSApp.mainMenu = bar
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }
    func updateMenu() {
        guard let h = hub, let b = item?.button else { return }
        let name =
            h.settings.paused
            ? "pause.circle" : (h.attention.isEmpty ? "waveform.path.ecg" : "checkmark.shield.fill")
        b.image = NSImage(systemSymbolName: name, accessibilityDescription: "Mac 事件中心")
        b.image?.isTemplate = true
        b.imagePosition = .imageLeading
        b.title = h.attention.isEmpty ? "" : " \(h.attention.count)"
        b.toolTip = "Mac 事件中心 · " + (h.settings.paused ? "已暂停" : "\(h.attention.count) 条待确认")
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ text: String, _ selector: Selector, _ key: String = "") {
            let item = menu.addItem(withTitle: text, action: selector, keyEquivalent: key)
            item.target = self
        }
        add("打开 Mac 事件中心", #selector(openHome))
        if !hub.attention.isEmpty { add("待确认  ·  \(hub.attention.count)", #selector(openApprovals)) }
        menu.addItem(.separator())
        add(hub.settings.paused ? "恢复接收" : "暂停接收", #selector(togglePause))
        add("设置", #selector(openSettings), ",")
        menu.addItem(.separator())
        add("退出 Mac 事件中心", #selector(quit), "q")
    }
    @objc private func openHome() {
        hub.go(.home)
        show()
    }
    @objc private func openSettings() {
        hub.go(.settings)
        show()
    }
    @objc private func openApprovals() {
        hub.go(.approvals)
        show()
    }
    @objc private func togglePause() { hub.togglePaused() }
    @objc private func quit() { NSApp.terminate(nil) }
    func windowDidEndLiveResize(_ notification: Notification) { userResized = true }
    private var pageHeight: CGFloat {
        guard let h = hub else { return 370 }
        switch h.page {
        case .home: return min(628, 184 + CGFloat(max(2, h.appIDs.count)) * 82 + (h.attention.isEmpty ? 0 : 88))
        case .app:
            if let id = h.selectedApp, [AppID.calendar, AppID.codex, AppID.boss, AppID.finder].contains(id) {
                return 590
            }
            return 455
        case .settings: return 675
        case .connections, .advanced: return 620
        default: return 555
        }
    }
    private func resizeForPage() {
        guard let w = window, !userResized, !w.styleMask.contains(.fullScreen), !w.inLiveResize,
            let screen = w.screen
        else { return }
        let visible = screen.visibleFrame
        let height = min(pageHeight, visible.height - 24)
        guard abs(w.frame.height - height) > 1 else { return }
        var new = w.frame
        new.origin.y = max(visible.minY, w.frame.maxY - height)
        new.size.height = height
        w.setFrame(new, display: true, animate: false)
    }
    func show() {
        guard let h = hub else { return }
        if window == nil {
            let host = NSHostingController(rootView: Dashboard(hub: h))
            let w = NSWindow(contentViewController: host)
            w.title = "Mac 事件中心"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.minSize = NSSize(width: 610, height: 345)
            let secondary = CommandLine.arguments.contains("--secondary")
            if let screen = (secondary ? NSScreen.screens.dropFirst().first : nil) ?? NSScreen.main {
                let rect = screen.visibleFrame
                let width = min(662, max(610, rect.width - 36))
                let height = min(pageHeight, rect.height - 24)
                w.setFrame(
                    NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height),
                    display: false)
            }
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let key = response.notification.request.identifier
        Task { @MainActor in
            if let h = self.hub {
                h.go(.approvals)
                if let id = UUID(uuidString: key), h.items.contains(where: { $0.id == id }) {
                    h.panel = .entry(id)
                }
                self.show()
            }
        }
        completionHandler()
    }
}
